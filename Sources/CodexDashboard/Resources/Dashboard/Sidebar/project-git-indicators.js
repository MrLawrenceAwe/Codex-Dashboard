const sidebarProjectGitIndicators = (() => {
  const contract = codexUIContracts.sidebarProjects;
  const labels = {
    uncommittedChanges: 'Uncommitted changes',
    unpushedCommits: 'Unpushed commits',
    uncommittedChangesAndUnpushedCommits: 'Uncommitted changes and unpushed commits',
  };
  let statuses = new Map();
  let hiddenPaths = new Set();
  let sidebar;

  function updateRows() {
    sidebar?.querySelectorAll(contract.selector).forEach(row => {
      const { name } = contract.metadata(row);
      const path = contract.localPath(row);
      const status = hiddenPaths.has(path) ? null : statuses.get(path);
      const label = row.querySelector('[data-marquee-text]');
      let marker = row.querySelector('[data-codex-project-git-status]');
      if (!status || !label) { marker?.remove(); return; }
      if (!marker) {
        marker = document.createElement('span');
        marker.setAttribute('data-codex-project-git-status', '');
        marker.setAttribute('role', 'status');
        marker.innerHTML = dashboardIcons.render('gitChanges');
      }
      // Keep the status outside the host's clipped, animated project-name wrapper.
      const colourButton = row.querySelector('[data-codex-project-colour]');
      if (marker.parentElement !== row || (colourButton && marker.nextElementSibling !== colourButton)) {
        row.insertBefore(marker, colourButton);
      }
      const description = `${name || 'Project'}: ${status}`;
      for (const attribute of ['aria-label', 'title']) {
        if (marker.getAttribute(attribute) !== description) marker.setAttribute(attribute, description);
      }
    });
  }

  function applyProjects(projects, threads) {
    statuses = new Map();
    threads.forEach(thread => {
      const status = labels[thread.projectGitStatus];
      if (thread.projectGroupPath && status && !statuses.has(thread.projectGroupPath)) {
        statuses.set(thread.projectGroupPath, status);
      }
    });
    projects.forEach(({ path, gitStatus }) => {
      const status = labels[gitStatus];
      if (status) statuses.set(path, status);
      else statuses.delete(path);
    });
    updateRows();
  }

  function setHiddenPaths(paths) {
    hiddenPaths = new Set(paths);
    updateRows();
  }

  function syncSidebar(nextSidebar) {
    sidebar = nextSidebar;
    updateRows();
  }

  function handleMutations(records, projectsChanged) {
    if (projectsChanged || records.some(record =>
      record.target instanceof Element && record.target.closest(contract.selector))) updateRows();
  }

  function destroy() {
    sidebar = undefined;
    statuses.clear();
    hiddenPaths.clear();
    document.querySelectorAll('[data-codex-project-git-status]').forEach(marker => marker.remove());
  }

  return { applyProjects, setHiddenPaths, syncSidebar, handleMutations, destroy };
})();
