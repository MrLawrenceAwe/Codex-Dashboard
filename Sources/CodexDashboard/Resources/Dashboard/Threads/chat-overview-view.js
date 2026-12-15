const chatOverviewView = (() => {
  const renderedMarkup = new WeakMap();
  let nativeToast;
  let nativeToastKey;

  function closeNotice() {
    nativeToast?.close();
    nativeToast = undefined;
    nativeToastKey = undefined;
  }

  function renderNotice(page, feedback) {
    const notice = page.querySelector('[data-chat-overview-notice]');
    const key = feedback ? JSON.stringify([feedback.kind, feedback.message]) : undefined;
    if (nativeToastKey !== key) closeNotice();
    if (feedback && page.classList.contains('is-open') && !nativeToast) {
      nativeToast = codexHost.showToast(feedback);
      if (nativeToast) nativeToastKey = key;
    }
    const message = nativeToast ? '' : feedback?.message ?? '';
    notice.hidden = !message;
    if (notice.textContent !== message) notice.textContent = message;
  }

  function childKey(element) {
    if (!(element instanceof Element)) return '';
    if (element.matches('[data-dashboard-thread-row]')) {
      return `thread:${element.dataset.dashboardThreadRow}`;
    }
    if (element.matches('[data-dashboard-project-group]')) {
      return `project:${element.dataset.dashboardProjectGroup}`;
    }
    if (element.matches('[data-dashboard-git-project]')) {
      return `git:${element.dataset.dashboardGitProject}`;
    }
    if (element.matches('[data-dashboard-section]')) {
      return `section:${element.dataset.dashboardSection}`;
    }
    if (element.matches('[data-dashboard-section-heading]')) return 'section-heading';
    if (element.matches('.dashboard-project-heading')) return 'project-heading';
    if (element.matches('.dashboard-project-list')) return 'project-list';
    if (element.matches('[data-dashboard-hidden-indicators]')) return 'hidden-indicators';
    if (element.matches('[data-dashboard-empty]')) return 'empty';
    return '';
  }

  function patchContainer(current, next) {
    for (const { name } of [...current.attributes]) {
      if (!next.hasAttribute(name)) current.removeAttribute(name);
    }
    for (const { name, value } of next.attributes) {
      if (current.getAttribute(name) !== value) current.setAttribute(name, value);
    }
    updateMarkup(current, next.innerHTML);
  }

  function updateMarkup(element, markup) {
    if (renderedMarkup.get(element) === markup) return;
    const template = document.createElement('template');
    template.innerHTML = markup;
    const nextChildren = [...template.content.children];
    const currentChildren = [...element.children];
    const currentByKey = new Map(currentChildren.map((child) => [childKey(child), child]));
    const canPatch = nextChildren.every((child) => childKey(child))
      && currentChildren.every((child) => childKey(child))
      && currentByKey.size === currentChildren.length;
    if (!canPatch) {
      element.replaceChildren(template.content);
    } else {
      const focused = document.activeElement;
      const children = nextChildren.map((nextChild) => {
        const key = childKey(nextChild);
        const currentChild = currentByKey.get(key);
        if (currentChild?.outerHTML === nextChild.outerHTML) return currentChild;
        if (currentChild && nextChild.matches(
          '[data-dashboard-section], [data-dashboard-project-group], .dashboard-project-list',
        )) {
          patchContainer(currentChild, nextChild);
          return currentChild;
        }
        return nextChild;
      });
      const retained = new Set(children);
      currentChildren.forEach((child) => {
        if (!retained.has(child)) child.remove();
      });
      // Moving even an unchanged node drops focus inside it. Remove obsolete
      // siblings first, then leave children already in their final position alone.
      children.forEach((child, index) => {
        if (element.children[index] !== child) {
          element.insertBefore(child, element.children[index] || null);
        }
      });
      if (focused !== document.activeElement && element.contains(focused)) {
        focused.focus({ preventScroll: true });
      }
    }
    renderedMarkup.set(element, markup);
  }

  function updateSidebarStatus({ unreadCount, runningCount, indicatedChangedProjectPaths }) {
    const unreadBadge = document.querySelector('[data-navigation-count]');
    if (unreadBadge) {
      unreadBadge.textContent = String(unreadCount);
      unreadBadge.hidden = unreadCount === 0;
      unreadBadge.setAttribute(
        'aria-label',
        `${unreadCount} unread ${unreadCount === 1 ? 'chat' : 'chats'}`,
      );
    }
    const spinner = document.querySelector('[data-navigation-running]');
    if (spinner) {
      const runningLabel = `${runningCount} running ${runningCount === 1 ? 'chat' : 'chats'}`;
      spinner.hidden = runningCount === 0;
      spinner.setAttribute('aria-label', runningLabel);
      spinner.setAttribute('title', runningLabel);
      const spinnerCount = spinner.querySelector('[data-navigation-running-count]');
      if (spinnerCount) spinnerCount.textContent = String(runningCount);
    }
    const changes = document.querySelector('[data-navigation-changes]');
    if (changes) {
      const changedProjectCount = indicatedChangedProjectPaths.size;
      const changedProjectNames = [...indicatedChangedProjectPaths]
        .map((path) => path.split('/').filter(Boolean).at(-1) || path)
        .slice(0, 3);
      const changedProjectLabel = `${changedProjectCount} ${changedProjectCount === 1 ? 'project has' : 'projects have'} uncommitted changes or unpushed commits${changedProjectNames.length ? `: ${changedProjectNames.join(', ')}` : ''}`;
      changes.hidden = changedProjectCount === 0;
      changes.setAttribute('aria-label', changedProjectLabel);
      changes.setAttribute('title', changedProjectLabel);
    }
  }

  function render({
    threads,
    filterMode,
    visibleItemLimit,
    collapsedProjectPaths,
    hiddenChangeIndicatorPaths,
    projectGitActionNotice,
    projectGitActionPending,
    markAllReadPending,
    markAllReadError,
    isThreadUnread,
    isCompletionTickVisible,
    state,
  }) {
    updateSidebarStatus(state);
    const page = document.getElementById(dashboardElements.elementIDs.chatOverviewPage);
    if (!page) return false;
    const feedback = filterMode === 'unread' && markAllReadError
      ? { message: markAllReadError, kind: 'error' } : projectGitActionNotice;
    renderNotice(page, feedback);
    const markAllRead = page.querySelector('[data-mark-all-read]');
    if (markAllRead) {
      markAllRead.hidden = filterMode !== 'unread' || (state.unreadCount === 0 && !markAllReadPending);
      markAllRead.disabled = markAllReadPending;
      markAllRead.textContent = markAllReadPending ? 'Marking as read…' : 'Mark all as read';
    }
    page.querySelectorAll('[data-filter]').forEach((button) => {
      const isActive = button.dataset.filter === filterMode;
      button.classList.toggle('is-active', isActive);
      button.setAttribute('aria-pressed', String(isActive));
    });
    const filterCounts = {
      unread: state.unreadCount,
      changedProjects: state.changedProjects.size,
    };
    page.querySelectorAll('[data-filter-count]').forEach((count) => {
      count.textContent = String(filterCounts[count.dataset.filterCount] ?? 0);
    });
    const { sections, displayedThreads, displayedProjects, hasMatches, hasMore } = chatOverviewQuery.selectThreads({
      threads,
      changedProjects: state.changedProjects,
      filterMode,
      isThreadUnread,
      visibleItemLimit,
    });
    const loadMore = page.querySelector('[data-load-more]');
    if (loadMore) loadMore.hidden = !hasMore;
    const list = page.querySelector('[data-thread-list]');
    list.classList.toggle('is-compact', filterMode === 'overview');
    list.classList.toggle('has-sections', filterMode === 'overview');
    if (!hasMatches) {
      const emptyMessage = filterMode === 'unread'
        ? 'You’re all caught up'
        : filterMode === 'changedProjects' ? 'No projects with pending changes' : 'No chats found';
      updateMarkup(list, `<div class="dashboard-empty" data-dashboard-empty><strong>${emptyMessage}</strong></div>`);
      return true;
    }
    const markup = sections
      ? chatOverviewListView.renderOverviewSections(sections, { isUnread: isThreadUnread, isCompletionTickVisible })
      : chatOverviewListView.renderThreadList(displayedThreads, {
        changedProjects: state.changedProjects,
        displayedProjects,
        projectGitActionPending,
        filterMode,
        collapsedProjectPaths,
        hiddenChangeIndicatorPaths,
        isUnread: isThreadUnread,
        isCompletionTickVisible,
      });
    updateMarkup(list, markup);
    return true;
  }

  return { render, updateSidebarStatus, closeNotice };
})();
