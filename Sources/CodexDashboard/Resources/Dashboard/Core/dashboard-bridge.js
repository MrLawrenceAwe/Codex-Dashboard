const sentMessageDictation = createSentMessageDictation();
const codexRPCClient = createCodexRPCClient();
const gitWorker = createGitWorker();
const pushControls = createPushControls(gitWorker);
const toolbarRepositoryStatus = createRepositoryStatus(gitWorker, {
  operationSource: 'dashboard_push_controls',
  timeout: 2000,
  timeoutMessage: 'Git did not confirm the repository status.',
});
const threadCatalog = createThreadCatalog();
const projectGitActions = createProjectGitActions({ gitWorker, requestRPC: codexRPCClient.request });
const gitToolbar = createGitToolbar({
  projectGitActions,
  gitActionsBlocked: threadCatalog.gitActionsBlocked,
  findThread: threadCatalog.findThread,
  prefetchRemote: pushControls.prefetchRemote,
  remoteState: pushControls.remoteState,
  subscribeRemote: pushControls.subscribeRemote,
  repositoryStatusReader: toolbarRepositoryStatus,
  repositoryState: pushControls.repositoryState,
});
const chatOverview = createChatOverview({ catalog: threadCatalog, projectGitActions });
const todoList = createTodoList({
  ...createTodoDependencies({ store: todoStore, imageStore: todoImageStore }),
  threadReferencesForProject: threadCatalog.threadReferencesForProject,
  findThread: threadCatalog.findThread,
});
const promptLibrary = createPromptLibrary({ findThread: threadCatalog.findThread });
const dashboardPages = [
  { controller: chatOverview, pageID: dashboardElements.elementIDs.chatOverviewPage,
    navigationID: dashboardElements.elementIDs.chatOverviewNavButton },
  { controller: todoList, pageID: dashboardElements.elementIDs.todoPage,
    navigationID: dashboardElements.elementIDs.todoNavButton },
  { controller: reviewLoopPage, pageID: dashboardElements.elementIDs.reviewPage,
    navigationID: dashboardElements.elementIDs.reviewNavButton },
];
const dashboardNavigation = createDashboardNavigation(dashboardPages);
const dashboardLifecycle = createDashboardLifecycle({
  ...dashboardNavigation,
  pages: dashboardPages,
  mountPages() {
    dashboardPages.forEach(({ controller }) => controller.mountPage());
    dashboardPages.forEach(({ controller }) => controller.mountNavigation());
  },
  mountFeatures() {
    sentMessageDictation.mount();
    pushControls.start();
    gitToolbar.mount();
    sidebarProjectHighlights.start();
    promptLibrary.mount();
    accountPopover.mount();
  },
  rebindFeatures() {
    gitToolbar.sync();
    promptLibraryButton.scheduleSync();
  },
  syncSidebarProjects(sidebar, sidebarChanged) {
    if (sidebarChanged) sidebarProjectHighlights.syncSidebar(sidebar);
    sidebarProjectGitIndicators.syncSidebar(sidebar);
    sidebarProjectRecency.syncSidebar(sidebar);
  },
  sidebarProjectsChanged(records, threadsChanged) {
    const contract = codexUIContracts.sidebarProjects;
    const projectRecords = records.filter(record =>
      record.type !== 'attributes' || contract.observedAttributes.includes(record.attributeName));
    const projectsChanged = contract.changedIn(projectRecords);
    sidebarProjectHighlights.handleMutations(projectRecords);
    sidebarProjectGitIndicators.handleMutations(projectRecords, projectsChanged);
    if (projectsChanged || threadsChanged) sidebarProjectRecency.updateOrder();
  },
  syncComposer: promptLibraryButton.scheduleSync,
  requestRender: chatOverview.requestRender,
  syncUsageLimitSidebarMarkers: chatOverview.syncUsageLimitSidebarMarkers,
  syncUnread: chatOverview.syncUnread,
  destroyFeatures() {
    sentMessageDictation.destroy();
    gitToolbar.destroy();
    projectGitActions.destroy();
    pushControls.destroy();
    gitWorker.destroy();
    codexRPCClient.destroy();
    dashboardPages.forEach(({ controller }) => controller.destroy());
    sidebarProjectHighlights.destroy();
    sidebarProjectGitIndicators.destroy();
    sidebarProjectRecency.destroy();
    promptLibrary.unmount();
    accountPopover.unmount();
  },
});

function ensureDashboardMounted() {
  const mounted = dashboardLifecycle.ensureMounted();
  chatOverview.startMonitoring();
  return mounted;
}

let savedProjects = [];

function applyThreads(nextThreads) {
  threadCatalog.applyThreads(nextThreads);
  sidebarProjectGitIndicators.applyProjects(savedProjects, threadCatalog.currentThreads());
  sidebarProjectRecency.applyThreads(threadCatalog.currentThreads());
  gitToolbar.sync();
  chatOverview.applyThreads();
  todoList.refreshThreadOptions();
  todoList.refreshSidebarActions();
  return true;
}

window.__codexDashboard = {
  version: DASHBOARD_VERSION,
  editDictationStatus: sentMessageDictation.status,
  probeEditDictation: sentMessageDictation.probe,
  readPushControls: pushControls.read,
  readGitToolbar: () => dashboardNavigation.isOpen() ? 'pending' : gitToolbar.readCompatibility(),
  selectedGitThreadID: () => dashboardNavigation.isOpen() ? null : gitToolbar.selectedThreadID(),
  requestAppServer: codexRPCClient.request,
  pendingReviewAction: reviewLoopPage.pendingAction,
  applyReviewPageSnapshot(snapshot) {
    if (composerPresets.applyModels(snapshot.models)) {
      promptLibrary.refresh();
      todoList.refreshPresetSummaries();
      chatOverview.requestRender();
    }
    return reviewLoopPage.applySnapshot(snapshot);
  },
  ensureMounted: ensureDashboardMounted,
  destroy() {
    dashboardLifecycle.destroy();
    threadCatalog.clear();
    savedProjects = [];
    delete window.__codexDashboard;
  },
  openChatOverview: () => dashboardNavigation.openPage(chatOverview),
  isOpen: dashboardNavigation.isOpen,
  openReviews: () => dashboardNavigation.openPage(reviewLoopPage),
  openTodos: () => dashboardNavigation.openPage(todoList),
  applyThreads,
  applyProjects(projects) {
    savedProjects = projects;
    threadCatalog.applyProjects(projects);
    gitToolbar.sync();
    sidebarProjectGitIndicators.applyProjects(projects, threadCatalog.currentThreads());
    chatOverview.applyProjects(projects);
    return true;
  },
  applyThreadChanges(changes) {
    const nextThreads = threadCatalog.threadsWithChanges(changes);
    return nextThreads !== null && applyThreads(nextThreads);
  },
  applyAccountPopoverSnapshot: accountPopover.applySnapshot,
  readQueuedAccountPopoverAction: accountPopover.readQueuedAction,
  acknowledgeAccountPopoverAction: accountPopover.acknowledgeAction,
  completeAccountPopoverAction: accountPopover.completeAction,
  exportPromptLibrary: () => JSON.stringify(promptStore.exportLibrary()),
  exportPendingPromptLibrary: () => {
    const library = promptStore.pendingLibrary();
    return library ? JSON.stringify(library) : null;
  },
  discardPendingPromptLibrary: () => promptStore.discardPendingLibrary(),
  acknowledgePendingPromptLibrary: (library) => promptStore.acknowledgePendingLibrary(library),
  applyPromptLibrary: (library) => {
    const changed = !promptStore.matchesLibrary(library);
    const applied = promptStore.applyLibrary(library);
    if (applied && changed) promptLibrary.refresh();
    return applied;
  },
};
return ensureDashboardMounted();
