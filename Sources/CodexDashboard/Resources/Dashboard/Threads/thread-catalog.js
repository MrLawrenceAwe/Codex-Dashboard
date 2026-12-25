function createThreadCatalog() {
  const blockedProjects = new Set();
  const blockedCheckouts = new Set();
  let threads = [];
  let threadsByID = new Map();

  function applyThreads(nextThreads) {
    blockedCheckouts.clear();
    for (const thread of nextThreads) {
      if (!thread.gitActionsBlockedUntilCompletion) continue;
      if (thread.checkoutPath) blockedCheckouts.add(thread.checkoutPath);
      if (thread.sharesGroupRepository && thread.projectGroupPath) blockedCheckouts.add(thread.projectGroupPath);
    }
    threads = nextThreads;
    threadsByID = new Map(threads.map((thread) => [thread.id, thread]));
    return threads;
  }

  function applyProjects(projects) {
    blockedProjects.clear();
    for (const project of projects) {
      if (project.gitActionsBlockedUntilCompletion) blockedProjects.add(project.path);
    }
  }

  function clear() {
    blockedProjects.clear();
    blockedCheckouts.clear();
    threads = [];
    threadsByID.clear();
  }

  function threadsWithChanges({ updatedThreads, orderedIDs }) {
    if (!orderedIDs && updatedThreads.some(thread => !threadsByID.has(thread.id))) return null;
    const updates = new Map(updatedThreads.map(thread => [thread.id, thread]));
    const next = orderedIDs
      ? orderedIDs.map(id => updates.get(id) ?? threadsByID.get(id))
      : threads.map(thread => updates.get(thread.id) ?? thread);
    return next.includes(undefined) ? null : next;
  }

  function threadReferencesForProject(project) {
    const projectID = String(project?.id || '').trim();
    if (!projectID) return [];
    return threads.filter((thread) => thread.projectID === projectID)
      .map((thread) => ({ id: thread.id, title: thread.title }));
  }
  return { gitActionsBlocked: path => blockedProjects.has(path) || blockedCheckouts.has(path),
    applyProjects,
    applyThreads, threadsWithChanges, clear, currentThreads: () => threads, findThread: (id) => threadsByID.get(id), threadReferencesForProject };
}
