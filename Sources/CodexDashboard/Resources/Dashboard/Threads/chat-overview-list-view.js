const chatOverviewListView = (() => {
  const gitActionLabels = { commit: 'Commit', push: 'Push' };
  const gitStatusLabels = {
    uncommittedChanges: 'Uncommitted',
    unpushedCommits: 'Unpushed',
    uncommittedChangesAndUnpushedCommits: 'Uncommitted · Unpushed',
  };

  function formatRelativeTime(recencyEpochMillis) {
    if (!recencyEpochMillis) return '';
    const seconds = Math.max(0, Math.round((Date.now() - Number(recencyEpochMillis || 0)) / 1000));
    if (seconds < 60) return 'just now';
    const minutes = Math.floor(seconds / 60);
    if (minutes < 60) return `${minutes}m ago`;
    const hours = Math.floor(minutes / 60);
    if (hours < 24) return `${hours}h ago`;
    return `${Math.floor(hours / 24)}d ago`;
  }

  function renderThreadRow(thread, {
    showProject = false,
    isUnread = false,
    isCompletionTickVisible = () => false,
    compact = false,
  } = {}) {
    const openLabel = `${isUnread ? 'Unread. ' : ''}Open chat: ${thread.title}`;
    const isCompleted = isCompletionTickVisible(thread);
    const isUsageLimitReached = thread.latestLifecycleEventKind === 'usageLimitReached';
    const statusMarkup = thread.runState === 'running'
      ? `<span class="dashboard-run-spinner" role="status" aria-label="Running" title="Running"></span><span class="dashboard-open-affordance" aria-hidden="true">${dashboardIcons.render('arrow')}</span>`
      : isUsageLimitReached
        ? `<span class="dashboard-usage-limit-status" role="status" aria-label="Interrupted because the usage limit was reached" title="This chat was interrupted because the usage limit was reached">${dashboardIcons.render('usageLimitReached')}<span>Interrupted</span></span>`
        : isCompleted
          ? `<span class="dashboard-completed-status" role="status" aria-label="Completed" title="Completed">${dashboardIcons.render('completed')}</span>`
          : `<span class="dashboard-open-affordance" aria-hidden="true">${dashboardIcons.render('arrow')}</span>`;
    return `<div class="dashboard-thread-row${compact ? ' is-compact' : ''}" data-dashboard-thread-row="${domUtils.escapeHTML(thread.id)}">
      <button type="button" class="dashboard-thread${compact ? ' is-compact' : ''}" data-run-state="${domUtils.escapeHTML(thread.runState)}" data-unread="${String(isUnread)}" data-open-thread="${domUtils.escapeHTML(thread.id)}" aria-label="${domUtils.escapeHTML(openLabel)}">
        <span class="dashboard-thread-copy">
          <span class="dashboard-thread-title-row">
            ${isUnread ? '<span class="dashboard-unread-dot" role="status" aria-label="Unread response" title="Unread response"></span>' : ''}
            <span class="dashboard-thread-heading" role="heading" aria-level="2">${domUtils.escapeHTML(thread.title)}</span>
            ${thread.isPinned ? `<span class="dashboard-pin" title="Pinned">${dashboardIcons.render('pin')}</span>` : ''}
          </span>
          ${compact
            ? `<span class="dashboard-meta">
                ${showProject ? `<span>${domUtils.escapeHTML(thread.projectName)}</span>` : ''}
                <span>${formatRelativeTime(thread.recencyEpochMillis)}</span>
              </span>`
            : `<span class="dashboard-thread-details">
                <span class="dashboard-thread-preview">${domUtils.escapeHTML(thread.preview || 'No preview available')}</span>
                <span class="dashboard-meta">
                  <span>${formatRelativeTime(thread.recencyEpochMillis)}</span>
                  ${thread.model ? `<span>${domUtils.escapeHTML(composerPresets.modelLabel(thread.model) || thread.model)}</span>` : ''}
                </span>
              </span>`}
        </span>
        <span class="dashboard-thread-actions">
          ${statusMarkup}
        </span>
      </button>
    </div>`;
  }

  function groupThreadsByProject(threads) {
    const groups = new Map();
    threads.forEach((thread) => {
      const path = thread.projectGroupPath ?? '';
      if (!groups.has(path)) groups.set(path, { path, name: thread.projectName, threads: [] });
      groups.get(path).threads.push(thread);
    });
    return [...groups.values()];
  }

  function renderProjectActions(projectPath, gitChange, indicatorsHidden, pending) {
    if (!gitChange) return '';
    const label = gitActionLabels[gitChange.actionID];
    const reason = gitChange.blocked
      ? 'Wait for a response working in this checkout to finish without interruption before committing or pushing these files.'
      : pending ? 'Wait for the current Git operation to finish' : '';
    return `
      <button type="button" class="dashboard-project-indicators" data-project-indicators="${domUtils.escapeHTML(projectPath)}" title="${indicatorsHidden ? 'Show change indicators for this project' : 'Hide change indicators for this project'}">${dashboardIcons.render(indicatorsHidden ? 'rotateCounterclockwise' : 'eyeOff')}<span>${indicatorsHidden ? 'Show change indicators' : 'Hide change indicators'}</span></button>
      <button type="button" class="dashboard-project-git-action" data-project-git-action="${domUtils.escapeHTML(projectPath)}" title="${reason || `${label} in this project’s repository`}"${reason ? ' disabled' : ''}>${dashboardIcons.render('gitChanges')}<span>${label}</span></button>`;
  }

  function renderProjectIdentity(projectName, projectPath) {
    return `<span class="dashboard-project-icon">${dashboardIcons.render('project')}</span>
      <span class="dashboard-project-copy">
        <span class="dashboard-project-name">${domUtils.escapeHTML(projectName)}</span>
        <span class="dashboard-project-path">${domUtils.escapeHTML(projectPath)}</span>
      </span>`;
  }

  function renderChangeStatus(gitChange, indicatorsHidden, showHiddenStatus) {
    if (!gitChange) return '';
    if (indicatorsHidden) {
      return showHiddenStatus
        ? '<span class="dashboard-project-indicators-hidden" title="Change indicators are hidden for this project">Indicators hidden</span>'
        : '';
    }
    const label = gitStatusLabels[gitChange.status];
    return `<span class="dashboard-git-changes" title="${label}">${dashboardIcons.render('gitChanges')}<span>${label}</span></span>`;
  }

  function renderOverviewSections({ running, recent }, { isUnread, isCompletionTickVisible }) {
    const renderRows = (items) => items.map((item) => renderThreadRow(item, {
      compact: true,
      showProject: true,
      isUnread: isUnread(item),
      isCompletionTickVisible,
    })).join('');
    return `<section class="dashboard-chat-section" data-dashboard-section="active" aria-label="Active chats">
      <h2 class="dashboard-chat-section-heading" data-dashboard-section-heading>Active <span>${running.length}</span></h2>
      ${running.length ? renderRows(running) : '<div class="dashboard-empty"><strong>No active chats</strong></div>'}
    </section><section class="dashboard-chat-section" data-dashboard-section="recent" aria-label="Recent chats">
      <h2 class="dashboard-chat-section-heading" data-dashboard-section-heading>Recent</h2>
      ${recent.length ? renderRows(recent) : '<div class="dashboard-empty"><strong>No recent chats</strong></div>'}
    </section>`;
  }

  function renderThreadList(displayedThreads, {
    changedProjects,
    displayedProjects,
    projectGitActionPending = false,
    filterMode,
    collapsedProjectPaths,
    hiddenChangeIndicatorPaths,
    isUnread,
    isCompletionTickVisible,
  }) {
    if (filterMode === 'changedProjects') {
      const projectCard = ({ path: projectPath, name: projectName }) => {
        return `
        <article class="dashboard-git-project" data-dashboard-git-project="${domUtils.escapeHTML(projectPath)}">
          <div class="dashboard-git-project-copy">
            ${renderProjectIdentity(projectName, projectPath)}
            ${renderChangeStatus(changedProjects.get(projectPath), hiddenChangeIndicatorPaths.has(projectPath), false)}
          </div>
          <span class="dashboard-project-summary">
            ${renderProjectActions(projectPath, changedProjects.get(projectPath), hiddenChangeIndicatorPaths.has(projectPath), projectGitActionPending)}
          </span>
        </article>`;
      };
      const projectsWithVisibleIndicators = [];
      const projectsWithHiddenIndicators = [];
      displayedProjects.forEach((project) => {
        (hiddenChangeIndicatorPaths.has(project.path) ? projectsWithHiddenIndicators : projectsWithVisibleIndicators).push(project);
      });
      return `
        ${projectsWithVisibleIndicators.map(projectCard).join('')}
        ${projectsWithHiddenIndicators.length ? `
          <details class="dashboard-hidden-indicators" data-dashboard-hidden-indicators>
            <summary><span class="dashboard-hidden-indicators-label">Indicators hidden</span><span class="dashboard-hidden-indicators-count">${projectsWithHiddenIndicators.length}</span></summary>
            <div class="dashboard-hidden-indicators-list">${projectsWithHiddenIndicators.map(projectCard).join('')}</div>
          </details>` : ''}`;
    }
    return groupThreadsByProject(displayedThreads).map(({ path: projectPath, name: project, threads: projectThreads }, index) => {
      const isCollapsed = collapsedProjectPaths.has(projectPath);
      const projectListID = `dashboard-project-${index}`;
      const indicatorsHidden = hiddenChangeIndicatorPaths.has(projectPath);
      return `
      <section class="dashboard-project-group${isCollapsed ? ' is-collapsed' : ''}" data-dashboard-project-group="${domUtils.escapeHTML(projectPath)}" aria-label="${domUtils.escapeHTML(project)} project">
        <header class="dashboard-project-heading">
          <button type="button" class="dashboard-project-toggle" data-project-toggle="${domUtils.escapeHTML(projectPath)}" aria-expanded="${String(!isCollapsed)}" aria-controls="${projectListID}">
            <span class="dashboard-project-title">
              <span class="dashboard-project-chevron">${dashboardIcons.render('chevron')}</span>
              ${renderProjectIdentity(project, projectThreads[0]?.scheduled ? '' : projectPath)}
              ${renderChangeStatus(changedProjects.get(projectPath), indicatorsHidden, true)}
            </span>
          </button>
          <span class="dashboard-project-summary">
            <span class="dashboard-project-count">${projectThreads.length} ${projectThreads.length === 1 ? 'chat' : 'chats'}</span>
            ${renderProjectActions(projectPath, changedProjects.get(projectPath), indicatorsHidden, projectGitActionPending)}
          </span>
        </header>
        <div class="dashboard-project-list" id="${projectListID}"${isCollapsed ? ' hidden' : ''}>${projectThreads.map((item) => renderThreadRow(item, { isUnread: isUnread(item), isCompletionTickVisible })).join('')}</div>
      </section>`;
    }).join('');
  }

  return { renderOverviewSections, renderThreadList };
})();
