const chatOverviewPage = (() => {
  function mount({ onFilter, onMarkAllRead, onLoadMore, onListClick }) {
    const pageHost = codexHost.pageHost();
    if (!pageHost) return false;
    const page = document.createElement('section');
    page.id = dashboardElements.elementIDs.chatOverviewPage;
    page.setAttribute('aria-label', 'Codex Chat overview');
    page.innerHTML = `
      <div class="dashboard-shell">
        <header class="dashboard-header">
          <h1>Chat overview</h1>
        </header>
        <div class="dashboard-section-header">
          <div class="dashboard-toolbar">
            <div class="dashboard-toolbar-group dashboard-filter-group">
              <span class="dashboard-control-label">Show</span>
              <div class="dashboard-filters" aria-label="Filter chats">
                <button type="button" data-filter="overview" class="is-active">Overview</button>
                <button type="button" data-filter="unread">Unread <span class="dashboard-filter-count" data-filter-count="unread">0</span></button>
                <button type="button" data-filter="changedProjects" aria-label="Local changes"><span class="dashboard-filter-label">Local changes</span> <span class="dashboard-filter-count" data-filter-count="changedProjects" aria-label="Projects with uncommitted changes or unpushed commits">0</span></button>
              </div>
            </div>
            <button type="button" class="dashboard-mark-all-read" data-mark-all-read hidden>Mark all as read</button>
          </div>
        </div>
        <main class="dashboard-list" data-thread-list></main>
        <button type="button" class="dashboard-load-more" data-load-more hidden>Load more</button>
        <div class="dashboard-notice" data-chat-overview-notice role="status" hidden><span class="dashboard-notice-icon" aria-hidden="true"></span><span data-notice-message></span></div>
      </div>`;
    page.querySelectorAll('[data-filter]').forEach((button) => {
      button.addEventListener('click', () => onFilter(button.dataset.filter));
    });
    page.querySelector('[data-mark-all-read]').addEventListener('click', onMarkAllRead);
    page.querySelector('[data-load-more]').addEventListener('click', onLoadMore);
    page.querySelector('[data-thread-list]').addEventListener('click', onListClick);
    pageHost.append(page);
    return true;
  }

  return { mount };
})();
