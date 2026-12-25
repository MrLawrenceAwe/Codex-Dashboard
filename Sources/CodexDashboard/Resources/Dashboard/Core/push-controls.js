function createPushControls(gitWorker) {
  const changes = new Map();
  const blockedEvents = ['pointerdown', 'mousedown', 'click', 'keydown'];
  let observer;
  let context;
  let generation = 0;
  let hasRemote = null;
  let lastState = 'waiting';
  const remoteCache = new Map();
  const remoteListeners = new Set();
  const remoteFreshness = 5000;
  let pendingRemote;
  let lastRequestedGeneration;
  let lastRequestedAt = 0;
  let remoteFailure = false;

  function cancelRemote() {
    const request = pendingRemote;
    pendingRemote = undefined;
    request?.cancel?.();
  }

  function finishRemote(request, value, repository) {
    if (request !== pendingRemote) return;
    pendingRemote = undefined;
    // Replies are scoped to the dialog and selected repository, including a
    // dialog closed and reopened before an earlier request completes.
    const forDialog = request.generation !== null;
    if (forDialog && (request.generation !== generation || request.path !== context?.path)) return;
    remoteCache.delete(request.path);
    remoteCache.set(request.path, { value, repository, checkedAt: Date.now() });
    if (remoteCache.size > 64) remoteCache.delete(remoteCache.keys().next().value);
    remoteListeners.forEach(listener => listener());
    if (!forDialog) return;
    hasRemote = value;
    remoteFailure = value === null;
    sync();
  }

  function requestRemote(path, hostConfig, dialogGeneration) {
    const request = { generation: dialogGeneration, path };
    pendingRemote = request;
    request.cancel = gitWorker.send(path, 'git-context', { hostConfig }, {
      operationSource: 'dashboard_push_controls',
      timeout: 2000,
      timeoutMessage: 'Git did not confirm the remote configuration.',
    }, (error, metadata) => {
      if (error) {
        finishRemote(request, null, null);
        return;
      }
      const hasRepository = ['complete', 'partial'].includes(metadata?.status);
      let value = null;
      if (hasRepository && Array.isArray(metadata.remotes)) {
        if (metadata.remotes.length > 0) value = true;
        else if (metadata.remotesOmitted === 0) value = false;
      }
      const repository = hasRepository ? true : metadata?.status === 'not_git' ? false : null;
      finishRemote(request, value, repository);
    });
  }

  function prefetchRemote(path) {
    if (!path?.startsWith('/') || context || pendingRemote?.path === path) return;
    if (!gitWorker.isAvailable()) return;
    const cached = remoteCache.get(path);
    if (cached && Date.now() - cached.checkedAt < remoteFreshness) return;
    cancelRemote();
    requestRemote(path, { id: 'local' }, null);
  }

  function remoteState(path) {
    return remoteCache.get(path)?.value ?? null;
  }

  function repositoryState(path) {
    return remoteCache.get(path)?.repository ?? null;
  }

  function subscribeRemote(listener) {
    remoteListeners.add(listener);
    return () => remoteListeners.delete(listener);
  }

  function restore() {
    for (const [item, attributes] of changes) {
      for (const [name, { previous, applied }] of attributes) {
        // Preserve an intervening host update rather than restoring stale values.
        if (item.getAttribute(name) !== applied) continue;
        const hostValue = ['aria-disabled', 'data-disabled'].includes(name)
          ? codexUIContracts.pushControlHostAttribute(item, name) : undefined;
        const restored = hostValue === undefined ? previous : hostValue;
        if (restored === null) item.removeAttribute(name);
        else item.setAttribute(name, restored);
      }
    }
    changes.clear();
  }

  function setAttribute(item, name, applied) {
    let attributes = changes.get(item);
    if (!attributes) changes.set(item, attributes = new Map());
    if (item.getAttribute(name) === applied) return;
    attributes.set(name, { previous: item.getAttribute(name), applied });
    item.setAttribute(name, applied);
  }

  function sync() {
    const next = codexUIContracts.pushControls();
    const selected = next?.local && next.threadID === codexUIContracts.selectedThreadID() ? next : null;
    if (selected?.dialog !== context?.dialog || selected?.path !== context?.path
      || selected?.threadID !== context?.threadID) {
      restore();
      // A matching dialog can reuse the toolbar's in-flight request.
      if (pendingRemote && (pendingRemote.generation !== null
        || (selected && pendingRemote.path !== selected.path))) cancelRemote();
      context = selected;
      const cached = context && remoteCache.get(context.path);
      hasRemote = cached && Date.now() - cached.checkedAt < remoteFreshness ? cached.value : null;
      remoteFailure = false;
      generation += 1;
    } else {
      context = selected;
    }
    if (!context) {
      if (next?.unsupported) lastState = 'incompatible';
      return;
    }
    if (!context.compatible) {
      if (lastState !== 'incompatible') generation += 1;
      cancelRemote();
      restore();
      hasRemote = null;
      lastState = 'incompatible';
      return;
    }
    lastState = 'compatible';
    if (lastRequestedGeneration !== generation || Date.now() - lastRequestedAt >= remoteFreshness) {
      lastRequestedGeneration = generation;
      lastRequestedAt = Date.now();
      if (pendingRemote) pendingRemote.generation = generation;
      else requestRemote(context.path, context.hostConfig, generation);
    }
    // Remove ownership of items replaced by Codex during a render.
    const pushItems = [context.commands.get('commit-and-push'), context.commands.get('push')];
    if ([...changes.keys()].some(item => !pushItems.includes(item))) restore();
    if (hasRemote !== false) { restore(); return; }
    for (const item of pushItems) {
      setAttribute(item, 'data-dashboard-no-remote', 'true');
      setAttribute(item, 'aria-disabled', 'true');
      setAttribute(item, 'data-disabled', 'true');
      setAttribute(item, 'title', 'No Git remote is configured for this repository.');
    }
  }

  function read() {
    sync();
    return {
      state: remoteFailure && context?.compatible ? 'remote-unavailable' : lastState,
      path: context?.compatible ? context.path : null,
    };
  }

  function block(event) {
    sync();
    if (hasRemote !== false || !context?.compatible) return;
    const target = event.target instanceof Element ? event.target : null;
    let item = target?.closest('[cmdk-item]');
    if (event.type === 'keydown') {
      if (event.key !== 'Enter' || !context.dialog.contains(target)) return;
      // Modified Enter and Enter in the message field activate the selected button.
      if (event.metaKey || event.ctrlKey || !item) {
        item = context.root.querySelector('[cmdk-item][data-selected="true"]');
      }
    }
    if (item !== context.commands.get('commit-and-push') && item !== context.commands.get('push')) return;
    event.preventDefault();
    event.stopImmediatePropagation();
  }

  function start() {
    if (observer) return;
    observer = new MutationObserver(records => {
      const containsDialog = node => node instanceof Element && (
        node.matches('[role="dialog"]')
          || (node.firstElementChild && node.querySelector('[role="dialog"]'))
      );
      if (context || records.some(record => record.type === 'attributes'
        ? record.target.matches('[role="dialog"]')
        : [...record.addedNodes, ...record.removedNodes].some(containsDialog))) sync();
    });
    observer.observe(document.body, {
      childList: true, subtree: true, attributes: true,
      attributeFilter: ['aria-disabled', 'data-disabled', 'cmdk-item', 'role'],
    });
    blockedEvents.forEach(type => document.addEventListener(type, block, true));
    sync();
  }

  function destroy() {
    cancelRemote();
    remoteCache.clear();
    remoteListeners.clear();
    observer?.disconnect();
    observer = undefined;
    blockedEvents.forEach(type => document.removeEventListener(type, block, true));
    restore();
    context = undefined;
    hasRemote = null;
  }

  return { start, destroy, read, prefetchRemote, remoteState, repositoryState, subscribeRemote };
}
