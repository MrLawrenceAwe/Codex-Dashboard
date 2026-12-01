const sidebarProjectRecency = (() => {
  const contract = codexUIContracts.sidebarProjects;
  const chatRecencyByID = new Map();
  const projectRecencyByID = new Map();
  let sidebar;
  let observer;
  let requestedOrder;

  function updateOrder() {
    if (!sidebar) return;
    const controls = contract.orderControls(sidebar, updateOrder);
    if (!controls) return;

    const { keys, localProjects, readChatRecency, applyOrder } = controls;
    if (!chatRecencyByID.size && !readChatRecency) return;
    const projects = localProjects.map(({ key }) => key);
    const recency = new Map(localProjects.map(({ key, id, chats }) => {
      let latest = projectRecencyByID.get(id) ?? 0;
      for (const chat of chats) {
        const hostTimestamp = readChatRecency?.(chat.key);
        latest = Math.max(latest, chatRecencyByID.get(chat.id) ?? 0, Number.isFinite(hostTimestamp) ? hostTimestamp : 0);
      }
      return [key, latest];
    }));
    const sorted = projects.toSorted((left, right) => recency.get(right) - recency.get(left));
    if (sorted.every((key, index) => key === projects[index])) {
      requestedOrder = undefined;
      return;
    }
    let index = 0;
    const next = keys.map(key => recency.has(key) ? sorted[index++] : key);
    const request = JSON.stringify([keys, next]);
    if (request === requestedOrder) return;
    requestedOrder = request;
    // Use Codex's own reorder action so the visible rows, keyboard navigation
    // and Show more all use the same order.
    applyOrder(next);
  }

  function applyThreads(threads) {
    if (!SORT_SIDEBAR_PROJECTS_BY_RECENCY) return;
    chatRecencyByID.clear();
    projectRecencyByID.clear();
    for (const { id, projectID, recencyEpochMillis } of threads) {
      if (!Number.isFinite(recencyEpochMillis)) continue;
      chatRecencyByID.set(id, recencyEpochMillis);
      if (projectID) {
        projectRecencyByID.set(projectID, Math.max(projectRecencyByID.get(projectID) ?? 0, recencyEpochMillis));
      }
    }
    updateOrder();
  }

  function mount() {
    if (!SORT_SIDEBAR_PROJECTS_BY_RECENCY) return;
    const nextSidebar = codexHost.sidebar();
    if (sidebar !== nextSidebar) {
      destroyObserver();
      sidebar = nextSidebar;
      if (sidebar) {
        observer = new MutationObserver(records => {
          if (contract.changedIn(records) || codexUIContracts.sidebarThreads.changedIn(records)) updateOrder();
        });
        observer.observe(sidebar, { childList: true, subtree: true,
          attributes: true, attributeFilter: [...contract.observedAttributes, ...codexUIContracts.sidebarThreads.observedAttributes] });
      }
    }
    updateOrder();
  }

  function destroyObserver() {
    observer?.disconnect();
    observer = undefined;
    requestedOrder = undefined;
  }

  function destroy() {
    destroyObserver();
    sidebar = undefined;
    chatRecencyByID.clear();
    projectRecencyByID.clear();
  }

  return { applyThreads, mount, destroy };
})();
