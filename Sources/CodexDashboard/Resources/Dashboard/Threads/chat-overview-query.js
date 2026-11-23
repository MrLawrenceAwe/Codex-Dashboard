const chatOverviewQuery = (() => {
  const actionsByGitStatus = {
    uncommittedChanges: 'commit',
    unpushedCommits: 'push',
    uncommittedChangesAndUnpushedCommits: 'commit',
  };
  function summarizeActivity(threads, isThreadUnread, hiddenChangeIndicatorPaths) {
    let runningCount = 0;
    const indicatedChangedProjectPaths = new Set();
    const changedProjects = new Map();
    const seenProjectPaths = new Set();
    let unreadCount = 0;

    threads.forEach((thread) => {
      if (thread.runState === 'running') runningCount += 1;
      if (isThreadUnread(thread)) unreadCount += 1;
      const projectPath = thread.projectGroupPath;
      if (projectPath && !seenProjectPaths.has(projectPath)) {
        seenProjectPaths.add(projectPath);
        const status = thread.projectGitStatus;
        const actionID = actionsByGitStatus[status];
        if (actionID) {
          changedProjects.set(projectPath, { status, actionID });
          if (!hiddenChangeIndicatorPaths.has(projectPath)) indicatedChangedProjectPaths.add(projectPath);
        }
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
      const projectPaths = [...new Set(matchingThreads.map(thread => thread.projectGroupPath))];
      const displayedProjectPaths = new Set(projectPaths.slice(0, visibleItemLimit));
      return {
        displayedThreads: matchingThreads.filter(thread => displayedProjectPaths.has(thread.projectGroupPath)),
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

  return { summarizeActivity, selectThreads };
})();
