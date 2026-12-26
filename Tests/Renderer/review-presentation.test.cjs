const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { test } = require('node:test');
const source = fs.readFileSync(path.join(__dirname,
  '../../Sources/CodexDashboard/Resources/Dashboard/Reviews/review-presentation.js'), 'utf8');
const presentation = vm.runInNewContext(`${source}\nreviewPresentation`, {
  composerPresets: { reasoningLabel: value => ({ high: 'High' })[value] || value },
});

test('round status reflects finding counts and read-only fix steps', () => {
  const round = { review: { findings: [{}] } };
  assert.equal(presentation.roundStatus(round), '1 finding');
  round.review.findings.push({});
  assert.equal(presentation.roundStatus(round), '2 findings');
  round.fixRequested = true;
  round.fixReportCorrectionRevision = 'base';
  const loop = { phase: 'running', rounds: [round] };
  assert.equal(presentation.roundStatus(round), 'Checking fix report');
  assert.equal(presentation.roundStages(loop)[1].description, 'Checking fix report');
  round.fixVerification = { targetRevision: 'advanced' };
  assert.equal(presentation.roundStatus(round), 'Reverifying fixes');
  assert.equal(presentation.roundStages(loop)[1].description, 'Reverifying fixes');
});

test('withdrawn findings finish evaluation without claiming a commit', () => {
  const loop = { phase: 'completed', rounds: [{ fixRequested: true,
    result: { outcome: 'withdrawn', fixCommit: null } }] };
  const stages = presentation.roundStages(loop);
  assert.equal(stages[0].state, 'done');
  assert.equal(stages[1].state, 'done');
  assert.equal(stages[1].description, 'Findings withdrawn; no commit needed');
  assert.equal(presentation.roundStatus(loop.rounds[0], false), 'Findings withdrawn');
});

test('fixed, clean, and ongoing verification retain distinct stage descriptions', () => {
  const loop = { phase: 'completed', rounds: [{ result: { outcome: 'fixed' } }] };
  assert.equal(presentation.roundStages(loop)[1].description, 'Done');
  loop.rounds[0].result.outcome = 'clean';
  assert.equal(presentation.roundStages(loop)[1].description, 'Not needed');
  loop.phase = 'running';
  loop.rounds[0] = { fixVerification: { targetRevision: 'merged-head' } };
  assert.equal(presentation.roundStages(loop)[1].description, 'Reverifying fixes');
  loop.phase = 'blocked';
  assert.equal(presentation.roundStages(loop)[1].state, 'blocked');
});

test('only fixed rounds display a fix commit; checked revisions are separate', () => {
  assert.equal(presentation.roundStatus({ result: {
    outcome: 'fixed', fixCommit: '1234567890', verifiedRevision: 'later-head',
  } }, false), 'Fixes committed · 12345678');
  for (const [outcome, label] of [['clean', 'No findings'], ['withdrawn', 'Findings withdrawn']]) {
    assert.equal(presentation.roundStatus({ result: { outcome, verifiedRevision: 'base-head' } }, false), label);
  }
  assert.equal(presentation.roundStatus({ result: {
    outcome: 'fixed', verifiedRevision: 'folder-fingerprint',
  } }, false, 'folder'), 'Fixes applied & verified');
});

test('settings retain labels, ordering, saved model fallback, and folder publishing wording', () => {
  const loop = { reviewType: 'organisation', projectContext: { kind: 'personal' }, priorityLimit: 'P0',
    preserveUICopy: true, liveTesting: true, muteTestPlayback: false, reloadExtensionBeforeTesting: true,
    speed: 'fast', workspaceKind: 'folder', pushToRemote: true,
    reviewSelection: { modelID: 'review', reasoningEffort: 'high' }, fixSelection: { modelID: 'saved' } };
  const labels = presentation.settingsLabels(loop, [{ modelID: 'review', displayName: 'Review model' }],
    [{ id: 'organisation', label: 'Structure', supportsProjectContext: false }]);
  assert.deepEqual(Array.from(labels), ['Structure', 'P0', 'UI copy unchanged',
    'Live testing enabled', 'Mute test playback: Off', 'Extension reload enabled', 'Fast',
    'Save and verify folder changes', 'Review: Review model · High', 'Fix: saved']);
  assert.equal(presentation.priorityLabel('P2'), 'P0–P2');
  assert.equal(presentation.phaseLabel({ phase: 'awaitingExtensionReload' }), 'Waiting for extension reload');
  assert.deepEqual(Array.from(presentation.settingsLabels({ reviewType: 'content' }, [], [])),
    ['content', 'Standard', 'Keep commits local',
      'Review: Not recorded', 'Fix: Not recorded']);
});

test('settings show project context only when the prompt uses it', () => {
  const types = [{ id: 'bugs', label: 'Bugs', supportsProjectContext: true },
    { id: 'content', label: 'Content', supportsProjectContext: false }];
  const context = { kind: 'personal' };
  const labels = (reviewType, projectContext) =>
    Array.from(presentation.settingsLabels({ reviewType, projectContext }, [], types));
  assert.deepEqual(labels('bugs', context).slice(0, 2), ['Bugs', 'Personal project']);
  assert.equal(labels('bugs').at(1), 'Project context not recorded');
  assert.equal(labels('content', { kind: 'general' }).at(1), 'Standard');
  assert.equal(labels('content', context).at(1), 'Standard');
});

test('controls distinguish queue, stopping, resume, pause, and explicit history', () => {
  const controls = loop => JSON.parse(JSON.stringify(presentation.controls(loop)));
  assert.deepEqual(controls({ phase: 'queued' }), [{ action: 'stop', label: 'Cancel queued loop' }]);
  assert.deepEqual(controls({ phase: 'stopping' }), [{ action: 'stop', label: 'Retry Stop' }]);
  for (const phase of ['paused', 'blocked']) {
    assert.equal(controls({ phase })[0].label, 'Resume');
  }
  assert.equal(controls({ phase: 'awaitingExtensionReload' })[0].label, 'Extension reloaded — continue');
  assert.equal(controls({ phase: 'running' })[0].label, 'Pause after round');
  assert.equal(controls({ phase: 'waiting' })[0].label, 'Pause');
  assert.deepEqual(controls({ phase: 'running', pauseRequested: true })[0],
    { action: 'pause', disabled: true, label: 'Pausing after round…' });
  const repeat = { action: 'repeatLoop', label: 'Repeat loop' };
  for (const phase of ['completed', 'limitReached', 'stopped']) {
    const finished = { id: 'loop', phase, isFinished: true };
    assert.deepEqual(controls(finished), [repeat, { action: 'moveToHistory', label: 'Move to history' }]);
    assert.deepEqual(controls({ ...finished, movedToHistoryAt: 123 }), [repeat]);
  }
});

test('metrics count addressed findings only in fixed rounds and deduplicate fix commits', () => {
  const metrics = presentation.metrics({ rounds: [
    { number: 1, result: { outcome: 'fixed', addressedFindingCount: 2, fixCommit: 'same' } },
    { number: 2, result: { outcome: 'fixed', addressedFindingCount: 1, fixCommit: 'same' } },
    { number: 3 },
    { number: 4, review: { findings: [{}, {}] }, result: { outcome: 'withdrawn' } },
  ] });
  assert.deepEqual(JSON.parse(JSON.stringify(metrics)),
    { roundLabel: 'Round 4', roundFindingCount: 2, loopAddressedFindingCount: 3, loopFixCommitCount: 1 });
});

function loadCardView() {
  const cardSource = fs.readFileSync(path.join(__dirname,
    '../../Sources/CodexDashboard/Resources/Dashboard/Reviews/review-loop-card-view.js'), 'utf8');
  const anchor = 'return { renderCards };';
  assert.equal(cardSource.split(anchor).length, 2);
  return vm.runInNewContext(`${cardSource.replace(anchor, 'return { renderFeedback, renderControls };')}\nreviewLoopCardView`, {
    reviewPresentation: presentation,
    domUtils: { escapeHTML: value => value },
  });
}

test('a clean final round labels cumulative findings and commits as loop totals', () => {
  const view = loadCardView();
  const feedback = {};
  const loop = { phase: 'completed', workspaceKind: 'git', rounds: [
    { number: 1, result: { outcome: 'fixed', addressedFindingCount: 2, fixCommit: 'fixed' } },
    { number: 2, review: { findings: [] }, result: { outcome: 'clean' } },
  ] };
  view.renderFeedback({ querySelector: () => feedback }, loop);
  const metrics = [...feedback.innerHTML.matchAll(/<dt>([^<]+)<\/dt><dd>([^<]+)<\/dd>/g)]
    .map(([, label, count]) => [label, count]);
  assert.deepEqual(metrics, [
    ['Findings this round', '0'],
    ['Findings addressed in loop', '2'],
    ['Fix commits in loop', '1'],
  ]);
  loop.workspaceKind = 'folder';
  view.renderFeedback({ querySelector: () => feedback }, loop);
  assert.doesNotMatch(feedback.innerHTML, /Fix commits in loop/);
});

test('pending control requests update availability without replacing cached buttons', () => {
  const view = loadCardView();
  let writes = 0;
  let buttons;
  const controls = {
    set innerHTML(markup) {
      writes++;
      buttons = [...markup.matchAll(/<button /g)].map(() => ({ dataset: {} }));
    },
    querySelectorAll: () => buttons,
  };
  const root = { querySelector: () => controls };
  const loop = { id: 'loop', phase: 'running' };
  view.renderControls(root, loop, null);
  const initialButtons = buttons;
  view.renderControls(root, loop, { kind: 'pause' });
  assert.equal(buttons, initialButtons);
  assert.ok(buttons.every(button => button.disabled));
  view.renderControls(root, loop, null);
  assert.equal(writes, 1);
  assert.ok(buttons.every(button => !button.disabled));
  loop.pauseRequested = true;
  view.renderControls(root, loop, null);
  assert.equal(buttons[0].disabled, true);
  assert.equal(buttons[1].disabled, false);
});
