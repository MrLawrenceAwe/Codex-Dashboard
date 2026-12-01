const sidebarProjectRecency = (() => {
  const contract = codexUIContracts.sidebarProjects;
  const codexProjectPrefix = 'codex:project:';
  let activity = new Map();
  let sidebar;
  let observer;
  let requestedOrder;
  let loadHostRecency;
  let hostRecencyReady = false;
  let getHostRecency;

  async function findHostRecency() {
    const entry = [...document.scripts].reverse().find(script =>
      script.type === 'module' && script.src.startsWith(location.origin + '/assets/'));
    if (!entry) return;
    const runtime = (await import(entry.src)).__webpack_require__;
    if (!runtime?.m) return;

    // Find Codex's existing Last updated selector without relying on hashed
    // bundle names or minified module and export identifiers.
    const isRecencySelector = value => typeof value === 'function'
      && String(value).includes('.byKey.get(')
      && String(value).includes('.summary,"updated_at")');
    const moduleID = Object.keys(runtime.m).find(id => isRecencySelector(runtime.m[id]));
    if (moduleID) return Object.values(runtime(moduleID)).find(isRecencySelector);
  }

  function updateOrder() {
    if (!sidebar) return;
    const controls = contract.orderControls(sidebar);
    if (!controls) return;

    // Codex supplies the full Projects list here, including rows under Show more.
    const { getHostValue, keys, projectByKey, onOrderChange } = controls;
    if (getHostValue && !hostRecencyReady) {
      loadHostRecency ??= findHostRecency().catch(() => undefined).then(reader => {
        getHostRecency = reader;
        hostRecencyReady = true;
        updateOrder();
      });
      return;
    }
    if (!activity.size && !getHostRecency) return;
    const projects = keys.filter(key => key.startsWith(codexProjectPrefix));
    const recency = new Map(projects.map(key => {
      const group = projectByKey?.get(key)?.group;
      let latest = activity.get(key) ?? 0;
      for (const threadKey of group?.threadKeys ?? []) {
        const hostTimestamp = getHostValue && getHostRecency?.(getHostValue, threadKey);
        latest = Math.max(latest, activity.get(threadKey) ?? 0, Number.isFinite(hostTimestamp) ? hostTimestamp : 0);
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
    onOrderChange(next);
  }

  function applyThreads(threads) {
    if (!SORT_SIDEBAR_PROJECTS_BY_RECENCY) return;
    activity = new Map();
    for (const { id, projectID, recencyEpochMillis } of threads) {
      if (!Number.isFinite(recencyEpochMillis)) continue;
      activity.set(`local:${id}`, recencyEpochMillis);
      if (projectID) {
        const key = codexProjectPrefix + projectID;
        activity.set(key, Math.max(activity.get(key) ?? 0, recencyEpochMillis));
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
    activity.clear();
  }

  return { applyThreads, mount, destroy };
})();
