const chatOverviewQuery = (() => {
  const actionsByGitStatus = {
    uncommittedChanges: 'commit',
    unpushedCommits: 'push',
    uncommittedChangesAndUnpushedCommits: 'commit',
  };
  function mergeScheduled(threads, scheduled) {
    if (!scheduled.size) return threads;
    return [...threads.filter(thread => !scheduled.has(thread.id)), ...scheduled.values()]
      .sort((a, b) => b.recencyEpochMillis - a.recencyEpochMillis);
  }

  function summarizeActivity(threads, isThreadUnread, hiddenChangeIndicatorPaths, projects = [], overrides = new Map()) {
    let runningCount = 0;
    const indicatedChangedProjectPaths = new Set();
    const changedProjects = new Map();
    const seenProjectPaths = new Set();
    let unreadCount = 0;

    function addProject(path, name, status) {
      seenProjectPaths.add(path);
      const effectiveStatus = overrides.get(path) ?? status;
      const actionID = actionsByGitStatus[effectiveStatus];
      if (!actionID) return;
      changedProjects.set(path, { name, status: effectiveStatus, actionID });
      if (!hiddenChangeIndicatorPaths.has(path)) indicatedChangedProjectPaths.add(path);
    }

    projects.forEach(({ path, name, gitStatus }) => addProject(path, name, gitStatus));
    threads.forEach((thread) => {
      if (thread.runState === 'running') runningCount += 1;
      if (isThreadUnread(thread)) unreadCount += 1;
      const projectPath = thread.projectGroupPath;
      if (projectPath && !seenProjectPaths.has(projectPath)) {
        addProject(projectPath, thread.projectName, thread.projectGitStatus);
      }
    });
    return { runningCount, unreadCount, indicatedChangedProjectPaths, changedProjects };
  }

  function selectThreads({
    threads,
    changedProjects,
    filterMode,
    isThreadUnread,
    visibleItemLimit,
  }) {
    if (filterMode === 'overview') {
      const running = threads.filter(thread => thread.runState === 'running');
      const recent = threads.filter(thread => thread.runState !== 'running');
      return {
        sections: { running, recent: recent.slice(0, visibleItemLimit) },
        hasMatches: threads.length > 0,
        hasMore: visibleItemLimit < recent.length,
      };
    }
    if (filterMode === 'changedProjects') {
      const matchingThreads = threads.filter(thread => changedProjects.has(thread.projectGroupPath));
      const projectPaths = [...changedProjects.keys()];
      const displayedProjectPaths = new Set(projectPaths.slice(0, visibleItemLimit));
      return {
        displayedThreads: matchingThreads.filter(thread => displayedProjectPaths.has(thread.projectGroupPath)),
        displayedProjects: projectPaths.slice(0, visibleItemLimit).map(path => ({
          path, name: changedProjects.get(path).name,
        })),
        hasMatches: projectPaths.length > 0,
        hasMore: visibleItemLimit < projectPaths.length,
      };
    }
    const matchingThreads = filterMode === 'unread' ? threads.filter(isThreadUnread) : [];
    return {
      displayedThreads: matchingThreads.slice(0, visibleItemLimit),
      hasMatches: matchingThreads.length > 0,
      hasMore: visibleItemLimit < matchingThreads.length,
    };
  }

  return { mergeScheduled, summarizeActivity, selectThreads };
})();
