function createTodoDependencies({ store, imageStore }) {
  function trackOperations() {
    const pending = new Set();
    return {
      run(operation) {
        const promise = operation();
        pending.add(promise);
        const finished = () => pending.delete(promise);
        void promise.then(finished, finished);
        return promise;
      },
      async wait() {
        while (pending.size) await Promise.all([...pending]);
        await Promise.resolve();
      },
    };
  }

  const saves = trackOperations();
  const transfers = trackOperations();
  window.__todoStoreForTests = store;
  window.__todoImageStoreForTests = imageStore;
  window.__waitForTodoSaves = saves.wait;
  window.__waitForTodoTransfers = transfers.wait;
  return { store, runSave: saves.run, runTransfer: transfers.run };
}

window.mockTodoProjectNewChat = function (projectID, onStartNewThread) {
  const row = document.querySelector(`[data-app-action-sidebar-project-id="${CSS.escape(projectID)}"]`);
  row.__reactFiber$test = { memoizedProps: {
    projectId: projectID,
    actions: { props: { group: { projectId: projectID }, onStartNewThread } },
  } };
};
