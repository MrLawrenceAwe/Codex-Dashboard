const gitStatus = (() => {
  const isCount = value => Number.isInteger(value) && value >= 0;
  const changedAndUnpushed = 'uncommittedChangesAndUnpushedCommits';

  function uncommittedCount(summary) {
    if (summary?.type !== 'success') return null;
    const counts = [summary.stagedCount, summary.unstagedCount, summary.untrackedCount];
    return counts.every(isCount) ? counts.reduce((total, count) => total + count, 0) : null;
  }

  function unpushedCount(summary) {
    return isCount(summary?.commitsAhead) ? summary.commitsAhead : null;
  }

  function fromCounts(uncommitted, unpushed) {
    if (uncommitted === null || unpushed === null) return null;
    if (uncommitted > 0) return unpushed > 0 ? changedAndUnpushed : 'uncommittedChanges';
    return unpushed > 0 ? 'unpushedCommits' : 'clean';
  }

  const hasUncommittedChanges = status => status === 'uncommittedChanges' || status === changedAndUnpushed;
  const hasUnpushedCommits = status => status === 'unpushedCommits' || status === changedAndUnpushed;
  const isKnown = status => status === 'clean' || hasUncommittedChanges(status) || hasUnpushedCommits(status);

  return { uncommittedCount, unpushedCount, fromCounts, hasUncommittedChanges, hasUnpushedCommits, isKnown };
})();

function createRepositoryStatus(gitWorker, requestOptions) {
  async function readChanges(path) {
    const summary = await gitWorker.request(path, 'status-summary', { includeUntrackedFiles: true }, requestOptions);
    const error = gitWorkerResultError(summary);
    if (error) throw error;
    return summary;
  }

  async function readUncommittedCount(path) {
    return gitStatus.uncommittedCount(await readChanges(path));
  }

  async function onlyUntracked(path) {
    const summary = await readChanges(path);
    return gitStatus.uncommittedCount(summary) > 0 && summary.stagedCount === 0 && summary.unstagedCount === 0;
  }

  async function readUnpushedCount(path) {
    const summary = await gitWorker.request(path, 'branch-ahead-count', { root: path }, requestOptions);
    const error = gitWorkerResultError(summary);
    if (error) throw error;
    return gitStatus.unpushedCount(summary);
  }

  async function readStatus(path) {
    const [uncommitted, unpushed] = await Promise.all([readUncommittedCount(path), readUnpushedCount(path)]);
    const status = gitStatus.fromCounts(uncommitted, unpushed);
    if (status === null) throw new Error('Git returned an incomplete repository status.');
    return status;
  }

  return { onlyUntracked, readUncommittedCount, readUnpushedCount, readStatus };
}
