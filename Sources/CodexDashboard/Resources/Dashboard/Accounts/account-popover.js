const accountPopover = (() => {
  const triggerAttribute = 'data-codex-accounts-trigger';
  const panelID = 'codex-accounts-panel';
  const requestPrefix = [...crypto.getRandomValues(new Uint32Array(4))].join('-');
  let requestSequence = 0;
  let snapshot = { accounts: [], activeAccountID: null, statusMessage: null, isBusy: false, windowMode: 'main' };
  let snapshotFingerprint = '';
  let observer;
  let outsidePointerHandler;
  let outsidePointerTimer;
  let escapeHandler;
  let pendingAction = null;

  function actionProgress() {
    if (!pendingAction) return null;
    if (pendingAction.acknowledged) return 'Request received. Checking Codex state…';
    return pendingAction.request.kind === 'restartForSignIn'
      ? 'Sign-in request queued…'
      : 'Account request queued…';
  }

  function clearPendingAction() {
    if (pendingAction) clearTimeout(pendingAction.timer);
    pendingAction = null;
  }

  function expireQueuedAction() {
    if (!pendingAction || pendingAction.acknowledged) return;
    clearPendingAction();
    snapshot = { ...snapshot, statusMessage: 'Account request could not reach the dashboard. Please try again.' };
    renderPanel();
    usageResetNotice.applySnapshot(snapshot.usageBlockage);
  }

  function queue(kind, accountID = null) {
    if (snapshot.isBusy || pendingAction) return;
    // Retain the panel while this request is pending, even if Codex removes
    // the profile-menu trigger. Only native completion or expiry releases it.
    pendingAction = {
      request: { requestID: `${requestPrefix}-${++requestSequence}`, kind, accountID },
      acknowledged: false,
      deadline: Date.now() + 15000,
      timer: setTimeout(expireQueuedAction, 15000),
    };
    renderPanel();
    usageResetNotice.applySnapshot(snapshot.usageBlockage);
  }

  function readQueuedAction() {
    if (pendingAction && !pendingAction.acknowledged && Date.now() >= pendingAction.deadline) expireQueuedAction();
    return JSON.stringify(pendingAction?.request || null);
  }

  function acknowledgeAction(requestID) {
    if (pendingAction?.request.requestID !== requestID) return false;
    clearTimeout(pendingAction.timer);
    pendingAction.timer = undefined;
    pendingAction.acknowledged = true;
    renderPanel();
    return true;
  }

  function completeAction(requestID, next) {
    if (pendingAction?.request.requestID !== requestID) return false;
    clearPendingAction();
    applySnapshot(next);
    renderPanel();
    return true;
  }

  function accountMarkup(account) {
    const disabled = snapshot.isBusy || pendingAction || account.isRefreshing ? ' disabled' : '';
    const initial = domUtils.escapeHTML(account.name.trim().slice(0, 1).toUpperCase() || '?');
    const usage = account.usageRows.map(usageMarkup).join('');
    const isMainWindow = snapshot.windowMode === 'main';
    const isSharedChatWindow = snapshot.windowMode === 'sharedChat';
    const canSwitch = !account.isActive && isMainWindow;
    const canOpenSeparateWindow = !isSharedChatWindow
      && (isMainWindow ? !account.requiresSignIn : !account.isActive);
    const canOpenSharedChatWindow = isSharedChatWindow ? !account.isActive : !account.requiresSignIn;
    return `<section class="codex-accounts-card" data-account-id="${account.id}">
      <div class="codex-accounts-heading">
        <span class="codex-accounts-avatar">${initial}</span>
        <strong>${domUtils.escapeHTML(account.name)}</strong>
        ${account.isActive ? '<span class="codex-accounts-active"><i></i>Active</span>' : ''}
      </div>
      <div class="codex-accounts-usage-list">${usage}</div>
      ${account.errorMessage ? `<div class="codex-accounts-error">${domUtils.escapeHTML(account.errorMessage)}</div>` : ''}
      ${account.requiresSignIn && canSwitch ? '<div class="codex-accounts-usage-note">Codex will restart signed out. Sign in to this account, then choose Save current account.</div>' : ''}
      <div class="codex-accounts-actions">
        ${canSwitch ? `<button class="is-primary" data-account-action="${account.requiresSignIn ? 'restartForSignIn' : 'switchAccount'}"${disabled}>${account.requiresSignIn ? 'Restart to sign in…' : 'Switch'}</button>` : ''}
        ${canOpenSeparateWindow ? `<button data-account-action="openSeparateAccountWindow"${disabled}>Open separate window</button>` : ''}
        ${canOpenSharedChatWindow ? `<button data-account-action="openSharedChatWindow"${disabled}>Open shared chat window</button>` : ''}
        <button data-account-action="refreshUsage"${disabled}>${account.isRefreshing ? 'Refreshing usage…' : 'Refresh usage'}</button>
        <button class="is-danger" data-account-action="removeSavedAccount"${disabled}>Remove saved account</button>
      </div>
    </section>`;
  }

  function usageMarkup(row) {
    if (row.label == null) return `<div class="codex-accounts-usage-note">${domUtils.escapeHTML(row.value)}</div>`;
    return `<div class="codex-accounts-usage">
      <span>${domUtils.escapeHTML(row.label)}:</span>
      <span>${domUtils.escapeHTML(row.value)}</span>
    </div>`;
  }

  function confirmAction(kind) {
    const messages = {
      removeSavedAccount: 'Remove this saved account from this device?',
      restartForSignIn: 'Codex will restart signed out. Sign in, then choose Save current account. Continue?',
    };
    return !messages[kind] || window.confirm(messages[kind]);
  }

  function renderPanel() {
    const panel = document.getElementById(panelID);
    if (!panel) return;
    const disabled = snapshot.isBusy || pendingAction ? ' disabled' : '';
    const progress = actionProgress();
    panel.innerHTML = `<header><strong>Accounts</strong><button data-account-close aria-label="Close accounts">×</button></header>
      <div class="codex-accounts-list">${snapshot.accounts.length
        ? snapshot.accounts.map(accountMarkup).join('')
        : '<div class="codex-accounts-empty">No saved accounts yet.</div>'}</div>
      ${progress || snapshot.statusMessage ? `<div class="codex-accounts-status">${domUtils.escapeHTML(progress || snapshot.statusMessage)}</div>` : ''}
      <footer>
        ${snapshot.windowMode === 'sharedChat' ? '<div class="codex-accounts-usage-note">Shared turns run one at a time. This window uses its own account.</div>' : ''}
        <button data-account-global="saveCurrentAccount"${disabled}><span>✓</span>Save current account</button>
        ${snapshot.windowMode !== 'main' ? '<div class="codex-accounts-usage-note">Add saved accounts from Accounts in the main window.</div>' : `<button data-account-global="restartForSignIn"${disabled}><span>＋</span>Add another account</button>`}
        ${snapshot.accounts.length > 1 ? `<button data-account-global="refreshInactiveUsage"${disabled}><span>↻</span>Refresh other accounts’ usage</button>` : ''}
      </footer>`;
    panel.querySelector('[data-account-close]')?.addEventListener('click', closePanel);
    panel.querySelectorAll('[data-account-action], [data-account-global]').forEach((button) => {
      const handleAction = (event) => {
        event.preventDefault();
        event.stopPropagation();
        if (button.disabled || (event.type === 'pointerdown' && event.button !== 0)) return;
        if (button.dataset.accountHandled === 'true') return;
        const id = button.closest('[data-account-id]')?.dataset.accountId;
        const action = button.dataset.accountAction || button.dataset.accountGlobal;
        if (!confirmAction(action)) return;
        button.dataset.accountHandled = 'true';
        queue(action, action === 'restartForSignIn' ? null : (id ?? null));
      };
      // Queue on pointerdown before Codex's profile-menu dismissal can cancel
      // the subsequent click. Keep click for keyboard activation.
      button.addEventListener('pointerdown', handleAction);
      button.addEventListener('click', handleAction);
    });
  }

  function openPanel(trigger) {
    closePanel();
    const panel = document.createElement('div');
    panel.id = panelID;
    panel.classList.toggle('is-light', domUtils.isLightSurface(trigger));
    const rect = trigger.closest('[role="menu"]')?.getBoundingClientRect()
      || trigger.getBoundingClientRect();
    const inset = 12;
    const width = Math.min(328, Math.max(0, innerWidth - inset * 2));
    const preferredLeft = rect.right + width + 20 <= innerWidth
      ? rect.right + 8
      : rect.left - width - 8;
    panel.style.width = `${width}px`;
    panel.style.left = `${Math.min(
      Math.max(inset, preferredLeft),
      Math.max(inset, innerWidth - width - inset),
    )}px`;
    panel.style.bottom = `${Math.max(12, innerHeight - rect.bottom)}px`;
    // The panel lives outside Codex's profile-menu portal. Prevent the host's
    // click-away handler from treating presses inside this overlay as outside
    // profile-menu interactions and removing the controls before `click` fires.
    panel.addEventListener('pointerdown', (event) => event.stopPropagation());
    panel.addEventListener('mousedown', (event) => event.stopPropagation());
    document.body.append(panel);
    renderPanel();
    outsidePointerHandler = (event) => {
      if (!panel.contains(event.target) && !trigger.contains(event.target)) closePanel();
    };
    escapeHandler = (event) => {
      if (event.key === 'Escape') closePanel();
    };
    const handler = outsidePointerHandler;
    outsidePointerTimer = setTimeout(() => {
      outsidePointerTimer = undefined;
      if (outsidePointerHandler === handler) {
        document.addEventListener('pointerdown', handler, true);
      }
    }, 0);
    document.addEventListener('keydown', escapeHandler, true);
  }

  function closePanel() {
    document.getElementById(panelID)?.remove();
    if (outsidePointerTimer !== undefined) {
      clearTimeout(outsidePointerTimer);
      outsidePointerTimer = undefined;
    }
    if (outsidePointerHandler) {
      document.removeEventListener('pointerdown', outsidePointerHandler, true);
      outsidePointerHandler = undefined;
    }
    if (escapeHandler) {
      document.removeEventListener('keydown', escapeHandler, true);
      escapeHandler = undefined;
    }
  }

  function mountTrigger() {
    if (document.querySelector(`[${triggerAttribute}]`)) return;
    const host = codexUIContracts.profileMenu();
    if (!host) return;
    const anchor = codexUIContracts.profileMenuAccountAnchor(host);
    const insertionParent = anchor?.parentElement;
    if (!anchor || !insertionParent || !host.contains(insertionParent)) return;
    const trigger = anchor.cloneNode(true);
    if (trigger instanceof HTMLButtonElement) trigger.type = 'button';
    trigger.setAttribute(triggerAttribute, '');
    trigger.querySelectorAll('kbd').forEach((shortcut) => shortcut.remove());
    const label = [...trigger.querySelectorAll('span')].find((span) => (
      span.textContent.trim() === 'Settings'
    ));
    if (label) {
      label.textContent = 'Accounts';
      trigger.querySelector('svg')?.replaceWith(accountIcon());
      const row = label.parentElement;
      const chevron = document.createElement('span');
      chevron.setAttribute('aria-hidden', 'true');
      chevron.textContent = '›';
      row?.append(chevron);
    } else {
      trigger.innerHTML = '<span>Accounts</span><span aria-hidden="true">›</span>';
    }
    trigger.addEventListener('pointerdown', (event) => event.stopPropagation());
    trigger.addEventListener('click', (event) => {
      event.preventDefault();
      event.stopPropagation();
      openPanel(trigger);
    });
    insertionParent.insertBefore(trigger, anchor);
  }

  function accountIcon() {
    const template = document.createElement('template');
    template.innerHTML = `<svg width="24" height="24" viewBox="0 0 24 24" fill="none"
      xmlns="http://www.w3.org/2000/svg"
      class="icon-xs shrink-0 opacity-75 group-focus:opacity-100 group-hover:opacity-100">
      <path d="M15.5 11a3.5 3.5 0 1 0 0-7 3.5 3.5 0 0 0 0 7ZM8.5 12a3 3 0 1 0 0-6 3 3 0 0 0 0 6ZM15.5 13c-3.1 0-5.5 1.8-5.5 4v2h11v-2c0-2.2-2.4-4-5.5-4ZM8.5 14C5.5 14 3 15.7 3 18v1h5v-2c0-1.1.4-2.1 1.2-3H8.5Z" fill="currentColor"/>
    </svg>`;
    return template.content.firstElementChild;
  }

  function handleMutations(records) {
    const triggerWasRemoved = records.some((record) => (
      [...record.removedNodes].some((node) => (
        node.nodeType === Node.ELEMENT_NODE
          && (node.matches?.(`[${triggerAttribute}]`) || node.querySelector?.(`[${triggerAttribute}]`))
      ))
    ));
    if (triggerWasRemoved) {
      if (!pendingAction) closePanel();
    }
    const shouldMountTrigger = !document.querySelector(`[${triggerAttribute}]`) && records.some((record) => (
      (record.type === 'attributes' ? [record.target] : [...record.addedNodes]).some((node) => {
        if (node.nodeType !== Node.ELEMENT_NODE) return false;
        return containsMenuNode(node);
      })
    ));
    if (shouldMountTrigger) mountTrigger();
  }

  function containsMenuNode(root) {
    // Ignore our own UI, but inspect the complete added subtree. Codex can
    // portal its profile menu through deep wrappers or use plain buttons.
    if (root.closest?.(`#${panelID}`)) return false;
    const selector = '[role="menu"], [role="menuitem"], button';
    return root.matches?.(selector) || (root.childElementCount > 0 && Boolean(root.querySelector?.(selector)));
  }

  function applySnapshot(next) {
    const candidate = next || snapshot;
    const candidateFingerprint = JSON.stringify(candidate);
    const changed = candidateFingerprint !== snapshotFingerprint;
    const hasPendingAction = pendingAction !== null;
    snapshot = candidate;
    snapshotFingerprint = candidateFingerprint;
    // Background snapshots must not complete a request. Only completeAction
    // releases it after native handling, including a blocked restart or failure.
    mountTrigger();
    if (changed || hasPendingAction) renderPanel();
    usageResetNotice.applySnapshot(snapshot.usageBlockage);
    return true;
  }

  function observeMutations() {
    // Keep a stable root: Codex removes the entire menu portal on close.
    // An observer attached inside that portal cannot see its own removal or
    // the next opening, leaving Accounts dependent on native refresh polling.
    observer.observe(document.body, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ['hidden', 'style', 'class', 'role'],
    });
  }

  function mount() {
    if (!observer) {
      observer = new MutationObserver(handleMutations);
      observeMutations();
    }
    mountTrigger();
    usageResetNotice.applySnapshot(snapshot.usageBlockage);
  }

  function unmount() {
    usageResetNotice.destroy();
    clearPendingAction();
    observer?.disconnect();
    observer = undefined;
    document.querySelector(`[${triggerAttribute}]`)?.remove();
    closePanel();
  }

  return { applySnapshot, readQueuedAction, acknowledgeAction, completeAction, mount, unmount };
})();
