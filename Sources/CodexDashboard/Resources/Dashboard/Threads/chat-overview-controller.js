function createChatOverview({ catalog, projectGitActions }) {
  // Snapshots are sorted newest-first on arrival; lookups preserve that order.
  const currentThreads = catalog.currentThreads;
  const runningChatsPopover = createRunningChatsPopover({ currentThreads, onOpenThread: openThread });
  const storedPreferences = chatOverviewPreferences.loadPreferences();
  let filterMode = storedPreferences.filterMode;
  const pageSize = 10;
  let visibleLimit = pageSize;
  const { collapsedProjectPaths, hiddenChangeIndicatorPaths } = storedPreferences;
  sidebarProjectGitIndicators.setHiddenPaths(hiddenChangeIndicatorPaths);
  let renderFrame;
  let renderFallbackTimer;
  const pageState = createPageVisibilityController({
    pageID: dashboardElements.elementIDs.chatOverviewPage,
    navigationID: dashboardElements.elementIDs.chatOverviewNavButton,
    rootClass: 'codex-dashboard-open',
  });
  let viewNeedsRender = true;
  let projectGitActionNotice = null;
  let projectGitNoticeTimer;
  let projectGitActionPending = false;
  const gitStatusOverrides = new Map();
  let savedProjects = [];
  let gitStatusTimer;
  let markAllReadPending = false;
  let markAllReadError = '';
  let destroyed = false;
  let readConfirmation;
  let unreadState;
  let scheduled = new Map();
  let refreshingScheduled = false;

  async function refreshScheduled() {
    if (destroyed || refreshingScheduled) return;
    refreshingScheduled = true;
    try {
      const rows = await codexHost.scheduledNotifications(scheduled);
      if (destroyed || (rows.length === scheduled.size && rows.every(row => scheduled.get(row.id) === row))) return;
      scheduled = new Map(rows.map(row => [row.id, row]));
      checkReadConfirmation();
      requestRender();
    } catch (error) {
      console.warn('Dashboard could not load Scheduled results', error);
    } finally {
      refreshingScheduled = false;
    }
  }

  function unreadCandidates() {
    return chatOverviewQuery.mergeScheduled(currentThreads(), scheduled);
  }
  const completionIndicators = createThreadCompletionIndicators({
    findThread: catalog.findThread,
    isThreadUnread: (thread) => unreadState.isThreadUnread(thread),
    onChange: requestRender,
  });
  unreadState = createThreadUnreadState({
    findThread: catalog.findThread,
    refreshScheduled,
    isOpen: pageState.isOpen,
    onChange: () => {
      requestRender();
      checkReadConfirmation();
    },
    completionIndicators,
  });
  const isThreadUnread = thread => scheduled.has(thread.id) || unreadState.isThreadUnread(thread);
  const isCompletionTickVisible = completionIndicators.isVisible;

  function savePreferences() {
    chatOverviewPreferences.savePreferences({
      filterMode,
      collapsedProjectPaths,
      hiddenChangeIndicatorPaths,
    });
  }

  function deriveViewState() {
    const state = chatOverviewQuery.summarizeActivity(
      currentThreads(), isThreadUnread, hiddenChangeIndicatorPaths, savedProjects, gitStatusOverrides,
    );
    for (const [path, change] of state.changedProjects) {
      change.blocked = catalog.gitActionsBlocked(path);
    }
    for (const row of scheduled.values()) {
      if (!catalog.findThread(row.id)) state.unreadCount += 1;
    }
    return state;
  }

  function openThread(thread) {
    if (thread.inbox) {
      codexHost.markScheduledRead(thread.id);
      void refreshScheduled();
    }
    closeChatOverview();
    codexHost.navigateToThread(thread);
  }

  function unconfirmedReadIDs(ids, scheduledIDs) {
    return ids.filter((id) => {
      const thread = catalog.findThread(id);
      return thread ? isThreadUnread(thread) : !scheduledIDs.has(id) || scheduled.has(id);
    });
  }

  function checkReadConfirmation() {
    if (!readConfirmation || unconfirmedReadIDs(readConfirmation.ids, readConfirmation.scheduledIDs).length) return;
    readConfirmation.finish([]);
  }

  function waitForReadConfirmation(ids, scheduledIDs) {
    return new Promise((resolve) => {
      const finish = (remaining) => {
        if (readConfirmation?.finish !== finish) return;
        clearTimeout(readConfirmation.timer);
        readConfirmation = undefined;
        resolve(remaining);
      };
      readConfirmation = {
        ids, scheduledIDs,
        finish,
        timer: window.setTimeout(() => finish(unconfirmedReadIDs(ids, scheduledIDs)), 5000),
      };
      checkReadConfirmation();
    });
  }

  async function markAllAsRead() {
    if (markAllReadPending) return;
    const unread = unreadCandidates().filter(isThreadUnread);
    const unreadIDs = unread.map(thread => thread.id);
    if (!unreadIDs.length) return;
    markAllReadPending = true;
    markAllReadError = '';
    projectGitActionNotice = null;
    renderChatOverview();
    try {
      const scheduledIDs = new Set(scheduled.keys());
      const chatIDs = unread.filter(thread => !thread.inbox || thread.unreadChat
        || unreadState.isThreadUnread(thread)).map(thread => thread.id);
      const { available, failedIDs } = chatIDs.length
        ? codexHost.markThreadsRead(chatIDs) : { available: true, failedIDs: [] };
      if (!available) {
        markAllReadError = 'Codex’s read-state action is unavailable. Restart Codex and try again.';
        return;
      }
      for (const thread of unread) {
        if (thread.inbox && !codexHost.markScheduledRead(thread.id)) failedIDs.push(thread.id);
      }
      void refreshScheduled();
      const submittedIDs = unreadIDs.filter((id) => !failedIDs.includes(id));
      unreadState.markReadRequested(submittedIDs);
      unreadState.syncUnread();
      const unconfirmedIDs = submittedIDs.length
        ? await waitForReadConfirmation(submittedIDs, scheduledIDs) : [];
      const failed = failedIDs.length + unconfirmedIDs.length;
      markAllReadError = failed
        ? `Codex could not confirm ${failed} ${failed === 1 ? 'chat' : 'chats'} as read. Try again.`
        : '';
    } catch {
      markAllReadError = 'Codex’s read-state action failed. Try again.';
    } finally {
      markAllReadPending = false;
      if (!destroyed) renderChatOverview();
    }
  }

  function scheduleGitStatusRefresh() {
    clearTimeout(gitStatusTimer);
    if (destroyed || !pageState.isOpen() || !gitStatusOverrides.size) return;
    gitStatusTimer = setTimeout(async () => {
      for (const path of gitStatusOverrides.keys()) {
        const status = await projectGitActions.readStatus(path).catch(() => null);
        if (destroyed || !pageState.isOpen()) return;
        if (status && gitStatusOverrides.has(path)) gitStatusOverrides.set(path, status);
      }
      applyThreads();
      scheduleGitStatusRefresh();
    }, 2000);
  }

  async function runGitActionForProject(projectPath) {
    if (projectGitActionPending) return;
    const gitChange = deriveViewState().changedProjects.get(projectPath);
    if (!gitChange || gitChange.blocked || !projectPath) return;
    projectGitActionPending = true;
    clearTimeout(projectGitNoticeTimer);
    projectGitActionNotice = { message: 'Preparing Git action…', kind: 'progress' };
    renderChatOverview();
    try {
      await projectGitActions.run(projectPath, gitChange.actionID, {
        isCurrent: () => !destroyed && pageState.isOpen() && !catalog.gitActionsBlocked(projectPath)
          && (savedProjects.some(project => project.path === projectPath)
            || currentThreads().some(thread => thread.projectGroupPath === projectPath)),
        report(message, completed = false) {
          clearTimeout(projectGitNoticeTimer);
          projectGitActionNotice = { message, kind: completed ? 'success' : 'progress' };
          if (!destroyed) renderChatOverview();
          if (completed) {
            projectGitNoticeTimer = setTimeout(() => {
              projectGitActionNotice = null;
              if (!destroyed) renderChatOverview();
            }, 3000);
          }
        },
      });
    } catch (error) {
      projectGitActionNotice = { message: String(error.message).slice(0, 600), kind: 'error' };
    } finally {
      const status = await projectGitActions.readStatus(projectPath).catch(() => null);
      if (!destroyed && status) gitStatusOverrides.set(projectPath, status);
      projectGitActionPending = false;
      scheduleGitStatusRefresh();
      if (!destroyed) renderChatOverview();
    }
  }

  function renderChatOverview() {
    cancelScheduledRender();
    runningChatsPopover.update();
    const state = deriveViewState();
    if (state.unreadCount === 0) markAllReadError = '';
    const rendered = chatOverviewView.render({
      threads: filterMode === 'unread' ? unreadCandidates() : currentThreads(),
      filterMode,
      visibleItemLimit: visibleLimit,
      collapsedProjectPaths,
      hiddenChangeIndicatorPaths,
      projectGitActionNotice,
      projectGitActionPending,
      markAllReadPending,
      markAllReadError,
      isThreadUnread,
      isCompletionTickVisible,
      state,
    });
    if (rendered) viewNeedsRender = false;
  }

  function cancelScheduledRender() {
    if (renderFrame !== undefined) cancelAnimationFrame(renderFrame);
    if (renderFallbackTimer !== undefined) clearTimeout(renderFallbackTimer);
    renderFrame = undefined;
    renderFallbackTimer = undefined;
  }

  function scheduleRender() {
    if (renderFrame !== undefined) return;
    renderFrame = requestAnimationFrame(() => {
      renderFrame = undefined;
      renderChatOverview();
    });
    // WebKit may heavily throttle animation frames for an occluded renderer.
    // Keep state updates timely there without affecting the normal visible-frame
    // path, which remains coalesced through requestAnimationFrame.
    renderFallbackTimer = window.setTimeout(() => {
      if (renderFrame === undefined) return;
      cancelAnimationFrame(renderFrame);
      renderFrame = undefined;
      renderFallbackTimer = undefined;
      renderChatOverview();
    }, 100);
  }

  function requestRender() {
    runningChatsPopover.update();
    if (pageState.isOpen()) {
      scheduleRender();
      return;
    }
    viewNeedsRender = true;
    chatOverviewView.updateSidebarStatus(deriveViewState());
  }

  function mountChatOverviewNavigationButton() {
    const existingButton = document.getElementById(dashboardElements.elementIDs.chatOverviewNavButton);
    if (existingButton) {
      runningChatsPopover.mount(existingButton);
      return true;
    }
    if (!mountDashboardNavigationButton({
      id: dashboardElements.elementIDs.chatOverviewNavButton,
      label: 'Chat overview',
      markup: `
      <div class="dashboard-nav-copy">
        <span class="dashboard-nav-icon">${dashboardIcons.render('threads')}</span>
        <span class="dashboard-nav-label">Chat overview</span>
      </div>
      <div class="dashboard-nav-status">
        <span class="dashboard-nav-spinner" data-navigation-running role="status" aria-label="0 running chats" title="0 running chats" hidden><span data-navigation-running-count aria-hidden="true">0</span></span>
        <span class="dashboard-nav-changes" data-navigation-changes role="status" aria-label="0 projects with uncommitted changes or unpushed commits" title="0 projects with uncommitted changes or unpushed commits" hidden>${dashboardIcons.render('gitChanges')}</span>
        <strong class="dashboard-nav-count" data-navigation-count aria-label="0 unread chats" hidden>0</strong>
      </div>`,
    })) return false;
    runningChatsPopover.mount(document.getElementById(dashboardElements.elementIDs.chatOverviewNavButton));
    chatOverviewView.updateSidebarStatus(deriveViewState());
    pageState.applyVisibility();
    return true;
  }

  function mountChatOverviewPage() {
    if (document.getElementById(dashboardElements.elementIDs.chatOverviewPage)) return true;
    viewNeedsRender = true;
    const mounted = chatOverviewPage.mount({
      onMarkAllRead: () => { void markAllAsRead(); },
      onFilter: (nextFilterMode) => {
        if (filterMode === nextFilterMode) return;
        filterMode = nextFilterMode;
        visibleLimit = pageSize;
        savePreferences();
        renderChatOverview();
      },
      onLoadMore: () => {
        visibleLimit += pageSize;
        renderChatOverview();
      },
      onListClick: (event) => {
        const projectIndicators = event.target.closest('[data-project-indicators]');
        if (projectIndicators) {
          event.preventDefault();
          const projectPath = projectIndicators.dataset.projectIndicators;
          if (hiddenChangeIndicatorPaths.has(projectPath)) hiddenChangeIndicatorPaths.delete(projectPath);
          else hiddenChangeIndicatorPaths.add(projectPath);
          projectGitActionNotice = null;
          sidebarProjectGitIndicators.setHiddenPaths(hiddenChangeIndicatorPaths);
          savePreferences();
          renderChatOverview();
          return;
        }
        const projectGitAction = event.target.closest('[data-project-git-action]');
        if (projectGitAction) {
          event.preventDefault();
          void runGitActionForProject(projectGitAction.dataset.projectGitAction);
          return;
        }
        const projectToggle = event.target.closest('[data-project-toggle]');
        if (projectToggle) {
          const projectPath = projectToggle.dataset.projectToggle;
          if (collapsedProjectPaths.has(projectPath)) collapsedProjectPaths.delete(projectPath);
          else collapsedProjectPaths.add(projectPath);
          savePreferences();
          renderChatOverview();
          return;
        }
        openThreadFromEvent(event);
      },
    });
    if (mounted) pageState.applyVisibility();
    return mounted;
  }

  function openThreadFromEvent(event) {
    const eventTarget = event.target instanceof Element ? event.target : null;
    const target = eventTarget?.closest('[data-open-thread]');
    if (!target) return;
    const thread = scheduled.get(target.dataset.openThread) ?? catalog.findThread(target.dataset.openThread);
    if (thread) openThread(thread);
  }

  function openChatOverview() {
    runningChatsPopover.close();
    if (!pageState.open()) return;
    void refreshScheduled();
    if (unreadState.syncUnread()) viewNeedsRender = true;
    if (viewNeedsRender) renderChatOverview();
    else chatOverviewView.updateSidebarStatus(deriveViewState());
    unreadState.scheduleUnreadSync(1500);
    scheduleGitStatusRefresh();
  }

  function closeChatOverview() {
    runningChatsPopover.close();
    pageState.close();
    chatOverviewView.closeNotice();
    viewNeedsRender = true;
    clearTimeout(gitStatusTimer);
    unreadState.scheduleUnreadSync();
  }

  function applyThreads() {
    for (const [path, status] of gitStatusOverrides) {
      const nativeStatus = savedProjects.find(project => project.path === path)?.gitStatus
        ?? currentThreads().find(thread => thread.projectGroupPath === path)?.projectGitStatus;
      if (!nativeStatus || nativeStatus === status) gitStatusOverrides.delete(path);
    }
    threadUsageLimitIndicators.applyThreads(currentThreads());
    unreadState.applyThreads(currentThreads());
    checkReadConfirmation();
    // A native refresh can update the catalog, unread state, and Git state in a
    // short burst. Keep the renderer responsive by applying only the latest
    // snapshot in the next frame instead of rebuilding the task list for each
    // delivery.
    if (pageState.isOpen()) {
      viewNeedsRender = true;
      scheduleRender();
    } else {
      requestRender();
    }
    return true;
  }

  function destroy() {
    destroyed = true;
    clearTimeout(projectGitNoticeTimer);
    clearTimeout(gitStatusTimer);
    gitStatusOverrides.clear();
    runningChatsPopover.destroy();
    readConfirmation?.finish(readConfirmation.ids);
    pageState.close();
    chatOverviewView.closeNotice();
    cancelScheduledRender();
    unreadState.destroy();
    completionIndicators.destroy();
    threadUsageLimitIndicators.destroy();
    viewNeedsRender = true;
  }


  return {
    mountNavigation: mountChatOverviewNavigationButton,
    mountPage: mountChatOverviewPage,
    applyVisibility: pageState.applyVisibility,
    startMonitoring: unreadState.startMonitoring,
    requestRender,
    syncUsageLimitSidebarMarkers: () => threadUsageLimitIndicators.applyThreads(currentThreads()),
    syncUnread: unreadState.syncUnread,
    destroy,
    open: openChatOverview,
    close: closeChatOverview,
    isOpen: pageState.isOpen,
    applyThreads,
    applyProjects(projects) {
      savedProjects = projects;
      applyThreads();
    },
  };
}
