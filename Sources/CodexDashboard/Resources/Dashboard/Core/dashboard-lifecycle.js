function createDashboardLifecycle(hooks) {
  const navigationEvents = ['pointerdown', 'mousedown', 'click', 'keydown'];
  const routeEvents = ['message', 'popstate', 'hashchange'];
  let structureObserver;
  let sidebarObserver;
  let composerObserver;
  let resizeObserver;
  let observedSidebar;
  let observedStructureRoot;
  let observedMutationSidebar;
  let observedComposerRoot;
  let repairFrame;
  let pendingUnreadSync = false;
  let pendingHostRebind = false;

  function handleNavigation(event) {
    if (event.type === 'message') {
      if (event.data?.type === 'navigate-to-route') {
        if (hooks.isOpen()) hooks.close();
        scheduleRepair({ rebindHosts: true });
      }
      return;
    }
    if (event.type === 'popstate' || event.type === 'hashchange') {
      if (hooks.isOpen()) hooks.close();
      scheduleRepair({ rebindHosts: true });
      return;
    }
    if (event.type === 'keydown') {
      const opensNewChat = (event.metaKey || event.ctrlKey) && event.key.toLowerCase() === 'n';
      if (hooks.isOpen() && opensNewChat) hooks.close();
      return;
    }
    const target = event.target instanceof Element ? event.target : null;
    const button = target?.closest('button');
    if (event.button === 0 && codexHost.shouldRedirectNewChat(button)) {
      // Codex can start navigation on pointerdown, before click. Block the
      // entire activation sequence, then perform our action once on click.
      event.preventDefault();
      event.stopImmediatePropagation();
      if (event.type === 'click') {
        if (hooks.isOpen()) hooks.close();
        codexHost.newChat();
        scheduleRepair({ rebindHosts: true });
      }
      return;
    }
    const page = target && hooks.pages.find(({ navigationID }) => target.closest(`#${navigationID}`));
    if (page) {
      event.preventDefault();
      event.stopPropagation();
      if (event.type === 'click') hooks.openPage(page.controller);
      return;
    }
    if (event.type === 'click' && target?.closest('aside')) {
      if (hooks.isOpen()) hooks.close();
      scheduleRepair({ rebindHosts: true });
    }
  }

  function syncContentInset() {
    const sidebar = codexHost.sidebar();
    const pageHost = codexHost.pageHost();
    const sidebarRect = sidebar?.getBoundingClientRect();
    const hostRect = pageHost?.getBoundingClientRect();
    const hostScale = pageHost?.offsetWidth > 0 ? hostRect.width / pageHost.offsetWidth : 1;
    const width = sidebarRect && hostRect && Number.isFinite(hostScale) && hostScale > 0
      ? Math.max(0, (sidebarRect.right - hostRect.left) / hostScale)
      : 0;
    document.documentElement.style.setProperty(
      '--codex-dashboard-content-left',
      `${Math.round(width)}px`,
    );
  }

  function observeSidebarSize() {
    const sidebar = codexHost.sidebar();
    if (!resizeObserver || sidebar === observedSidebar) return;
    resizeObserver.disconnect();
    if (sidebar) resizeObserver.observe(sidebar);
    observedSidebar = sidebar;
  }

  function attachPage() {
    const pageHost = codexHost.pageHost();
    hooks.pages.forEach(({ pageID }) => {
      const page = document.getElementById(pageID);
      if (page && pageHost && page.parentElement !== pageHost) pageHost.append(page);
    });
  }

  function composerRoot() {
    const composer = codexUIContracts.composer();
    return composer?.closest('form') || composer?.parentElement || null;
  }

  function observeHosts() {
    const structureRoot = codexHost.pageHost();
    if (structureObserver && structureRoot !== observedStructureRoot) {
      structureObserver.disconnect();
      if (structureRoot) structureObserver.observe(structureRoot, { childList: true, subtree: true });
      observedStructureRoot = structureRoot;
    }
    const sidebar = codexHost.sidebar();
    const sidebarChanged = sidebar !== observedMutationSidebar;
    if (sidebarChanged) {
      sidebarObserver.disconnect();
      if (sidebar) sidebarObserver.observe(sidebar, {
        childList: true,
        subtree: true,
        attributes: true,
        attributeFilter: [
          ...codexUIContracts.sidebarThreads.observedAttributes,
          ...codexUIContracts.sidebarProjects.observedAttributes,
        ],
      });
      observedMutationSidebar = sidebar;
    }
    hooks.syncSidebarProjects(sidebar, sidebarChanged);
    const root = composerRoot();
    if (composerObserver && root !== observedComposerRoot) {
      composerObserver.disconnect();
      if (root) composerObserver.observe(root, { childList: true, subtree: true });
      observedComposerRoot = root;
    }
  }

  function scheduleRepair({ syncUnread = false, rebindHosts = false } = {}) {
    pendingUnreadSync ||= syncUnread;
    pendingHostRebind ||= rebindHosts;
    if (repairFrame !== undefined) return;
    repairFrame = requestAnimationFrame(() => {
      repairFrame = undefined;
      const shouldSyncUnread = pendingUnreadSync;
      const shouldRebindHosts = pendingHostRebind;
      pendingUnreadSync = false;
      pendingHostRebind = false;
      mountPagesAndNavigation();
      observeSidebarSize();
      if (shouldRebindHosts) {
        observeHosts();
        hooks.rebindFeatures();
      }
      if (shouldSyncUnread) {
        hooks.syncUsageLimitSidebarMarkers();
        if (hooks.syncUnread()) hooks.requestRender();
      }
    });
  }

  function containsDashboardElement(node) {
    if (!(node instanceof Element)) return false;
    return Object.values(dashboardElements.elementIDs).includes(node.id);
  }

  function handleStructureMutations(records) {
    const dashboardWasRemoved = records.some((record) => (
      [...record.removedNodes].some(containsDashboardElement)
    ));
    const dashboardElementIsMissing = hooks.pages.some(({ pageID, navigationID }) =>
      !document.getElementById(pageID) || !document.getElementById(navigationID));
    if (!dashboardWasRemoved && !dashboardElementIsMissing && observedStructureRoot?.isConnected
      && observedMutationSidebar?.isConnected !== false) return;
    scheduleRepair({ rebindHosts: true });
  }

  function handleSidebarMutations(records) {
    const threadsChanged = codexUIContracts.sidebarThreads.changedIn(records);
    hooks.sidebarProjectsChanged(records, threadsChanged);
    if (threadsChanged) {
      hooks.syncUsageLimitSidebarMarkers();
      scheduleRepair({ syncUnread: true });
    }
  }

  function handleComposerMutations() {
    if (composerRoot() !== observedComposerRoot) {
      scheduleRepair({ rebindHosts: true });
      return;
    }
    hooks.syncComposer();
  }

  function mountPagesAndNavigation() {
    // Feature mount methods are idempotent and own their element-presence checks.
    hooks.mountPages();
    attachPage();
    hooks.pages.forEach(({ controller }) => controller.applyVisibility());
  }

  function ensureMounted() {
    if (!document.body) return false;
    if (!document.getElementById(dashboardElements.elementIDs.style)) {
      const style = document.createElement('style');
      style.id = dashboardElements.elementIDs.style;
      style.textContent = DASHBOARD_CSS;
      document.head.append(style);
    }
    mountPagesAndNavigation();
    // Reconcile markers on health checks too, including after host DOM repairs
    // when the catalog itself has not changed.
    hooks.syncUsageLimitSidebarMarkers();
    syncContentInset();
    hooks.mountFeatures();
    if (!structureObserver) {
      structureObserver = new MutationObserver(handleStructureMutations);
      sidebarObserver = new MutationObserver(handleSidebarMutations);
      composerObserver = new MutationObserver(handleComposerMutations);
      navigationEvents.forEach((type) => document.addEventListener(type, handleNavigation, true));
      routeEvents.forEach((type) => window.addEventListener(type, handleNavigation, true));
    }
    observeHosts();
    if (!resizeObserver && typeof ResizeObserver !== 'undefined') {
      resizeObserver = new ResizeObserver(syncContentInset);
      observeSidebarSize();
    }
    return Boolean(document.getElementById(dashboardElements.elementIDs.style))
      && hooks.pages.every(({ pageID, navigationID }) =>
        document.getElementById(pageID) && document.getElementById(navigationID));
  }

  function destroy() {
    hooks.destroyFeatures();
    structureObserver?.disconnect();
    sidebarObserver?.disconnect();
    composerObserver?.disconnect();
    resizeObserver?.disconnect();
    if (repairFrame !== undefined) cancelAnimationFrame(repairFrame);
    navigationEvents.forEach((type) => document.removeEventListener(type, handleNavigation, true));
    routeEvents.forEach((type) => window.removeEventListener(type, handleNavigation, true));
    structureObserver = undefined;
    sidebarObserver = undefined;
    composerObserver = undefined;
    resizeObserver = undefined;
    observedSidebar = undefined;
    observedStructureRoot = undefined;
    observedMutationSidebar = undefined;
    observedComposerRoot = undefined;
    repairFrame = undefined;
    pendingUnreadSync = false;
    pendingHostRebind = false;
    document.documentElement.classList.remove('codex-dashboard-open');
    document.documentElement.style.removeProperty('--codex-dashboard-content-left');
    Object.values(dashboardElements.elementIDs).forEach((id) => document.getElementById(id)?.remove());
  }

  return { destroy, ensureMounted };
}
