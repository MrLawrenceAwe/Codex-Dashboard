async function loadCodexRendererRuntime() {
  const entry = [...document.scripts].reverse().find(script =>
    script.type === 'module' && script.src.startsWith(location.origin + '/assets/'));
  return entry && (await import(entry.src)).__webpack_require__;
}

const codexUIContracts = (() => {
  const composerSelectors = [
    'textarea[placeholder="Do anything"]',
    '[contenteditable="true"][data-placeholder="Do anything"]',
    '[contenteditable="true"][role="textbox"]',
    'textarea',
    '[contenteditable="true"]',
  ];
  const composerAddButtonSelectors = [
    'button[aria-label="Add"]',
    'button[aria-label^="Add "]',
    'button[aria-label*="attachment" i]',
    'button[data-testid="composer-plus-btn"]',
    'button[data-testid="composer-attachment-button"]',
  ];

  const { isVisible } = domUtils;

  function reactFiber(element) {
    if (!element) return null;
    const key = Object.keys(element).find(key => key.startsWith('__reactFiber$'));
    return key ? element[key] : null;
  }

  function* parentFibers(element) {
    for (let fiber = currentFiber(reactFiber(element)); fiber; fiber = fiber.return) yield fiber;
  }

  function currentFiber(fiber) {
    // DOM nodes retain their original fiber while React alternates trees.
    // Follow child membership through shared/bailout parents to the mounted tree.
    if (!fiber?.alternate) return fiber;
    const alternate = fiber.alternate;
    let a = fiber;
    let b = alternate;
    while (a.return) {
      const parentA = a.return;
      const parentB = parentA.alternate;
      if (!parentB) {
        if (!parentA.return) break;
        a = b = parentA.return;
        continue;
      }
      if (parentA.child === parentB.child) {
        for (let child = parentA.child; child; child = child.sibling) {
          if (child === a) return fiber;
          if (child === b) return alternate;
        }
        return fiber;
      }
      if (a.return !== b.return) {
        a = parentA;
        b = parentB;
        continue;
      }
      let found = false;
      for (const parent of [parentA, parentB]) {
        for (let child = parent.child; child; child = child.sibling) {
          if (child !== a && child !== b) continue;
          const same = child === a;
          a = same ? parent : parent.alternate;
          b = same ? parent.alternate : parent;
          found = true;
          break;
        }
        if (found) break;
      }
      if (!found) return fiber;
    }
    return a.stateNode?.current === a ? fiber : alternate;
  }

  // Inspect speech controller props during startup/transcription, before the
  // dictation footer or realtime orb mounts. Avoid translated button labels.
  function hasHostSpeechInput() {
    if (document.querySelector('[data-dictation-view], [data-realtime-voice-orb]')) return true;
    const visited = new Set();
    for (const element of document.querySelectorAll('button, [data-composer-body]')) {
      for (const fiber of parentFibers(element)) {
        if (visited.has(fiber)) break;
        visited.add(fiber);
        const props = fiber.memoizedProps;
        if (!props || typeof props !== 'object') continue;
        if (props.isDictating === true || props.isDictationStarting === true || props.isTranscribing === true) return true;
        if (typeof props.startDictation === 'function' && (props.isStarting === true || props.isPreparing === true)) return true;
        const phase = props.realtimeSession?.thread?.phase;
        if (typeof phase === 'string' && phase !== 'inactive') return true;
      }
    }
    return false;
  }

  function hasActiveSpeechInput() {
    // Focus changes must also respect our own edit session; its guard only checks host speech.
    return hasHostSpeechInput()
      || Boolean(document.querySelector('[data-edit-dictation-state=starting], [data-edit-dictation-state=recording], [data-edit-dictation-state=transcribing]'));
  }

  function sidebar() {
    return document.querySelector('aside.app-shell-left-panel, aside');
  }

  function navigation() {
    // The app rail precedes Home navigation; only the latter owns chat rows.
    const root = sidebar();
    if (!root) return null;
    return root.querySelector('nav:not([data-app-navigation-rail]), [role="navigation"]')
      || (root.matches('[role="navigation"]') ? root : null);
  }

  function visibleAction(label, root = document) {
    return [...root.querySelectorAll('[role="menuitem"], button')].find((element) => (
      (element.textContent.trim() === label || element.textContent.trim().startsWith(label))
        && isVisible(element)
    ));
  }

  function profileMenu() {
    const logout = visibleAction('Log out');
    const settings = visibleAction('Settings');
    if (!logout || !settings) return null;
    const semanticMenu = logout.closest('[role="menu"]');
    if (semanticMenu) return semanticMenu;
    const sharedParent = logout.parentElement?.parentElement;
    return sharedParent && sharedParent.contains(settings) ? sharedParent : logout.parentElement;
  }

  function usageResetAction() {
    return [...document.querySelectorAll('button')].find((button) => (
      button.textContent.trim() === 'Reset usage'
        && !button.closest('#codex-usage-blockage')
        && isVisible(button)
        && !button.matches(':disabled, [aria-disabled="true"]')
        && !button.closest('[inert], [aria-hidden="true"]')
    )) || null;
  }

  function profileMenuTrigger() {
    return [...document.querySelectorAll('button[aria-haspopup="menu"]')].find((button) => (
      isVisible(button) && button.getAttribute('aria-label') === 'Open profile menu'
    )) || null;
  }

  function profileMenuAccountAnchor(menu) {
    return menu ? visibleAction('Settings', menu) || null : null;
  }

  const threadIDAttribute = 'data-app-action-sidebar-thread-id';
  const threadTitleSelector = '[data-thread-title-trigger]';
  const sidebarThreads = {
    selector: `[${threadIDAttribute}]`,
    observedAttributes: [threadIDAttribute, 'data-thread-title-trigger'],
    localID(row) {
      const value = row?.getAttribute(threadIDAttribute) || '';
      return value.startsWith('local:') ? value.slice('local:'.length) || null : null;
    },
    titleElement(row) {
      return row?.querySelector(threadTitleSelector) || null;
    },
    title(row) {
      return String(row.querySelector(`${threadTitleSelector}, [data-marquee-text]`)?.textContent
        || [...row.childNodes].filter(node => !(node instanceof Element)
          || !node.matches('button, svg'))
          .map(node => node.textContent).join('')).trim();
    },
    changedIn(records) {
      const containsRow = node => node instanceof Element
        && (node.matches(sidebarThreads.selector) || Boolean(node.querySelector(sidebarThreads.selector)));
      return records.some(record => {
        if (record.type === 'attributes') return sidebarThreads.observedAttributes.includes(record.attributeName);
        const target = record.target instanceof Element ? record.target : record.target?.parentElement;
        return Boolean(target?.closest(sidebarThreads.selector))
          || [...record.addedNodes, ...record.removedNodes].some(containsRow);
      });
    },
  };

  function threadRows() {
    return [...document.querySelectorAll(sidebarThreads.selector)];
  }

  const projectAttributes = {
    row: 'data-app-action-sidebar-project-row',
    id: 'data-app-action-sidebar-project-id',
    name: 'data-app-action-sidebar-project-label',
  };
  const localProjectKeyPrefix = 'codex:project:';
  const localThreadKeyPrefix = 'local:';
  let sidebarChatRecency;

  const sidebarProjects = {
    selector: `[${projectAttributes.row}][${projectAttributes.id}]`,
    observedAttributes: Object.values(projectAttributes),
    orderControls(sidebar, onRecencyReady) {
      for (const row of sidebar.querySelectorAll(sidebarProjects.selector)) {
        for (const fiber of parentFibers(row)) {
          const props = fiber.memoizedProps;
          if (props?.threadContainerId === 'projects' && props.mode === 'project'
            && Array.isArray(props.keys) && typeof props.onOrderChange === 'function') {
            const getHostValue = sidebarAppScope(fiber)?.get;
            if (getHostValue && !sidebarChatRecency) {
              sidebarChatRecency = { ready: false };
              findSidebarChatRecency().catch(() => undefined).then(read => {
                sidebarChatRecency.read = read;
                sidebarChatRecency.ready = true;
                onRecencyReady();
              });
            }
            if (getHostValue && !sidebarChatRecency.ready) return null;

            // These keys include local projects hidden under Show more.
            const localProjects = props.keys.filter(key => key.startsWith(localProjectKeyPrefix)).map(key => ({
              key,
              id: key.slice(localProjectKeyPrefix.length),
              chats: Array.from(props.projectByKey?.get(key)?.group?.threadKeys ?? [], key => ({
                key,
                id: typeof key === 'string' && key.startsWith(localThreadKeyPrefix)
                  ? key.slice(localThreadKeyPrefix.length) : null,
              })),
            }));
            const read = sidebarChatRecency?.read;
            return {
              keys: props.keys,
              localProjects,
              readChatRecency: getHostValue && read ? key => read(getHostValue, key) : undefined,
              applyOrder: props.onOrderChange,
            };
          }
        }
      }
      return null;
    },
    metadata(row) {
      return {
        id: String(row?.getAttribute(projectAttributes.id) || '').trim(),
        name: String(row?.getAttribute(projectAttributes.name) || '').trim(),
      };
    },
    localPath(row) {
      const { id } = sidebarProjects.metadata(row);
      if (!id) return null;
      for (const fiber of parentFibers(row)) {
        const group = (fiber.memoizedProps || fiber.pendingProps)?.group;
        if (group?.projectId !== id || group.projectKind !== 'local') continue;
        const path = String(group.path || '');
        if (path.trim()) return path;
      }
      return null;
    },
    containingRow(element) {
      return element.closest(`[${projectAttributes.id}]`);
    },
    findRow(projectID) {
      return document.querySelector(`[${projectAttributes.id}="${CSS.escape(projectID)}"]`);
    },
    changedIn(records) {
      const selector = `[${projectAttributes.row}]`;
      const containsProject = node => node instanceof Element
        && (node.matches(selector) || Boolean(node.querySelector(selector)));
      return records.some(record => record.type === 'attributes'
        ? record.attributeName === projectAttributes.row || record.target.matches(selector)
        : [...record.addedNodes, ...record.removedNodes].some(containsProject));
    },
  };

  function sidebarAppScope(fiber) {
    // The sidebar shares the window's app scope with its chat and request clients.
    for (let parent = fiber; parent; parent = parent.return) {
      for (const scope of parent.updateQueue?.memoCache?.data?.flat() ?? []) {
        if (scope?.scope?.__scopeBrand === 'AppScope' && typeof scope.get === 'function') return scope;
      }
      for (let hook = parent.memoizedState; hook; hook = hook.next) {
        const scope = hook.memoizedState?.current;
        if (scope?.scope?.__scopeBrand === 'AppScope' && typeof scope.get === 'function') return scope;
      }
    }
    return null;
  }

  // Scheduled results and sidebar read flags are independent. Resolve the
  // window's selectors once, without depending on minified module IDs.
  let scheduledBindings;
  async function findScheduledBindings() {
    const runtime = await loadCodexRendererRuntime();
    if (!runtime?.m) return null;
    const modules = Object.entries(runtime.m);
    function exportsMatching(...markers) {
      const matches = modules.filter(([, factory]) => markers.every(marker => String(factory).includes(marker)));
      return matches.length === 1 ? Object.values(runtime(matches[0][0])) : [];
    }
    const history = exportsMatching('.readHistoryThreadIds()', '.readSidebarRuns()');
    const readHistory = history.find(fn => String(fn).includes('.readHistory('));
    const sidebarKey = history.find(key => Array.isArray(key) && key.includes('sidebar'));
    if (!sidebarKey) return null;
    const sidebarSelectors = exportsMatching('allSidebarThreadKeys:', 'pinnedBeforeThreadId:')
      .filter(value => value?.cache === 'cached');
    const isUnread = exportsMatching('startupUnread', '.byKey.has(')
      .find(fn => /\.byKey\.has\(\w+\)\?[^:]+\.has\(/.test(String(fn)));
    const setRead = exportsMatching('.setInboxItemReadState(')
      .find(fn => String(fn).includes('.setInboxItemReadState('));
    return { sidebarKey, sidebarSelectors, isUnread, readHistory, setRead };
  }

  function scheduledScope() {
    return sidebarAppScope(parentFibers(sidebar()).next().value);
  }

  async function scheduledNotifications(previous) {
    const scope = scheduledScope();
    if (!scope) return [];
    scheduledBindings ??= await findScheduledBindings();
    if (!scheduledBindings) return [];
    const { sidebarKey, sidebarSelectors, isUnread, readHistory } = scheduledBindings;
    const data = scope.queryClient.getQueryData(sidebarKey);
    if (!data) return [];
    const runs = new Map(data.unreadRunCounts.unreadRuns.map(run => [run.threadId, run]));
    const inboxIDs = new Set(runs.keys());
    const unreadChats = new Set();
    // Sidebar chats can remain unread after the corresponding inbox result
    // was read. Ignore stale IDs no longer in the window's sidebar.
    if (isUnread) {
      const keys = sidebarSelectors.map(selector => scope.get(selector))
        .find(value => Array.isArray(value?.allSidebarThreadKeys))?.allSidebarThreadKeys ?? [];
      const visible = new Set(keys);
      for (const run of data.recentRuns) {
        const key = 'local:' + run.threadId;
        if (visible.has(key) && isUnread(scope.get, key)) {
          unreadChats.add(run.threadId);
          runs.set(run.threadId, run);
        }
      }
    }
    const rows = [];
    for (const [id, run] of runs) {
      const inbox = inboxIDs.has(id);
      const unreadChat = unreadChats.has(id);
      const cached = previous.get(id);
      if (cached && cached.inbox === inbox && cached.unreadChat === unreadChat && cached.title === run.automationName) {
        rows.push(cached);
        continue;
      }
      let item;
      try {
        const history = await readHistory({ threadId: id, limit: 1 });
        item = history.items.find(entry => entry.threadId === id);
      } catch { /* A missing preview must not hide the notification. */ }
      rows.push({
        id, inbox, unreadChat, scheduled: true, runState: 'idle',
        title: run.automationName || item?.title || 'Scheduled task',
        preview: item?.description || (inbox ? 'Unread result' : 'Unread chat'),
        recencyEpochMillis: item?.createdAt ?? 0,
        projectName: 'Scheduled', projectGroupPath: 'Scheduled',
      });
    }
    return scope === scheduledScope() ? rows : [];
  }

  function markScheduledRead(id) {
    const scope = scheduledScope();
    if (!scope || !scheduledBindings?.setRead) return false;
    scheduledBindings.setRead(scope, { threadId: id }, true);
    return true;
  }

  let appServerClientKey;

  async function findAppServerClientKey() {
    const runtime = await loadCodexRendererRuntime();
    if (!runtime?.m) return null;
    const modules = Object.keys(runtime.m).filter(id => {
      const source = String(runtime.m[id]);
      return source.includes('mcp_request_enqueued') && source.includes('getPendingRequestCount(')
        && source.includes('mcp-request-abandon');
    });
    if (modules.length !== 1) return null;
    const [clientKey, ...otherExports] = Object.values(runtime(modules[0]));
    return otherExports.length ? null : clientKey;
  }

  async function localAppServerClient() {
    const scope = sidebarAppScope(parentFibers(sidebar()).next().value);
    if (!scope) return null;
    appServerClientKey ??= await findAppServerClientKey();
    if (!appServerClientKey) return null;
    const client = scope.get(appServerClientKey, 'local');
    return client?.hostId === 'local' && typeof client.sendRequest === 'function' ? client : null;
  }

  async function findSidebarChatRecency() {
    const runtime = await loadCodexRendererRuntime();
    if (!runtime?.m) return;

    // Match Codex's Last updated selector across hashed bundle and export names.
    const isRecencySelector = value => typeof value === 'function'
      && String(value).includes('.byKey.get(')
      && String(value).includes('.summary,"updated_at")');
    const moduleID = Object.keys(runtime.m).find(id => isRecencySelector(runtime.m[id]));
    if (moduleID) return Object.values(runtime(moduleID)).find(isRecencySelector);
  }

  function projects() {
    const seen = new Set();
    return [...document.querySelectorAll(sidebarProjects.selector)].reduce((result, row) => {
      const { id, name } = sidebarProjects.metadata(row);
      if (!id || !name || seen.has(id)) return result;
      const path = sidebarProjects.localPath(row)?.trim() || '';
      seen.add(id);
      result.push({ id, name, path });
      return result;
    }, []);
  }

  function startProjectChat(projectID) {
    const row = sidebarProjects.findRow(projectID);
    // The project row carries its own New chat action. Clicking the row itself
    // can just expand it, and the global New chat action can open a projectless draft.
    for (const fiber of parentFibers(row)) {
      const action = fiber.memoizedProps?.actions?.props;
      if (action?.group?.projectId !== projectID || typeof action.onStartNewThread !== 'function') continue;
      if (action.newThreadDisabledReason != null) return false;
      action.onStartNewThread();
      return true;
    }
    return false;
  }

  function threadRow(threadID) {
    // Codex retains hidden workspace/sidebar copies. Clicking those rows can
    // select a stale chat surface instead of navigating the visible workspace.
    return [...document.querySelectorAll(
      `[${threadIDAttribute}="${CSS.escape(`local:${threadID}`)}"]`,
    )].find(isVisible) || null;
  }

  function isThreadSelected(threadID) {
    return threadRow(threadID)?.getAttribute('aria-current') === 'page'
      || activeComposerThreadID() === threadID;
  }

  function* activeComposerAncestorProps() {
    for (let host = composer()?.parentElement; host && host !== document.body; host = host.parentElement) {
      for (const fiber of parentFibers(host)) {
        yield fiber.memoizedProps || fiber.pendingProps;
      }
    }
  }

  function activeComposerThreadID() {
    for (const props of activeComposerAncestorProps()) {
      if (typeof props?.conversationId === 'string') return props.conversationId;
    }
    return null;
  }

  function selectedThreadID() {
    const composerID = activeComposerThreadID();
    if (composerID) return composerID;
    const row = threadRows().find((row) => isVisible(row) && row.getAttribute('aria-current') === 'page');
    return sidebarThreads.localID(row);
  }

  function activeComposerExplicitlyHasNoProject() {
    for (const props of activeComposerAncestorProps()) {
      if (props && Object.hasOwn(props, 'selectedProject')) return props.selectedProject === null;
    }
    return false;
  }

  function activeComposerProjectID() {
    for (const props of activeComposerAncestorProps()) {
      const project = props?.selectedProject;
      if (project?.type === 'local' && typeof project.projectId === 'string' && project.projectId.trim()) {
        return project.projectId.trim();
      }
    }
    return null;
  }

  function activeComposerProject() {
    const projectID = activeComposerProjectID();
    if (!projectID) return null;

    const projectRow = sidebarProjects.findRow(projectID);
    for (const fiber of parentFibers(projectRow)) {
      const props = fiber.memoizedProps || fiber.pendingProps;
      const group = props?.group;
      const path = String(group?.path || '');
      if (group?.projectId === projectID && group?.projectKind === 'local' && path.trim()) {
        return {
          name: String(group.label || '').trim()
            || path.split('/').filter(Boolean).at(-1)
            || path,
          path,
        };
      }
    }
    return null;
  }

  // DOM nodes retain their original fiber across React's alternating commits.
  // Follow committed parent child-lists, including shared bailout subtrees.
  function committedFiber(fiber, cache) {
    if (!fiber) return null;
    if (cache.has(fiber)) return cache.get(fiber);
    let current = null;
    if (!fiber.return) {
      current = fiber.stateNode?.current || (fiber.alternate ? null : fiber);
    } else {
      const parent = committedFiber(fiber.return, cache);
      let child = parent?.child;
      while (child) {
        if (child === fiber || child === fiber.alternate) {
          current = child;
          break;
        }
        child = child.sibling;
      }
    }
    cache.set(fiber, current);
    if (fiber.alternate) cache.set(fiber.alternate, current);
    return current;
  }

  function threadUnreadStates() {
    const unreadStates = new Map();
    const fiberCache = new Map();
    threadRows().forEach((row) => {
      const threadID = sidebarThreads.localID(row);
      if (!threadID) return;
      let fiber = committedFiber(reactFiber(row), fiberCache);
      while (fiber) {
        const props = fiber.memoizedProps;
        if (props?.conversationId === threadID && typeof props?.isUnread === 'boolean') {
          unreadStates.set(props.conversationId, props.isUnread);
          break;
        }
        fiber = committedFiber(fiber.return, fiberCache);
      }
    });
    return unreadStates;
  }

  function cachedReadAction(value, visited) {
    if (!value || typeof value !== 'object' || visited.has(value)) return null;
    visited.add(value);
    if (typeof value.markThreadAsRead === 'function'
        && typeof value.markThreadAsUnread === 'function') return value.markThreadAsRead;
    const entries = Array.isArray(value) ? value : value.data;
    if (!Array.isArray(entries)) return null;
    for (const entry of entries) {
      const action = cachedReadAction(entry, visited);
      if (action) return action;
    }
    return null;
  }

  function markThreadsRead(threadIDs) {
    // Codex caches its sidebar action callbacks on the committed row fiber.
    // The read callback accepts any local task ID, including one outside the sidebar.
    const fiberCache = new Map();
    let markRead = null;
    for (const row of threadRows()) {
      if (!sidebarThreads.localID(row)) continue;
      let fiber = committedFiber(reactFiber(row), fiberCache);
      while (fiber && !markRead) {
        const visited = new Set();
        markRead = cachedReadAction(fiber.updateQueue?.memoCache?.data, visited);
        let hook = fiber.memoizedState;
        for (let count = 0; hook && !markRead && count < 100; count += 1) {
          markRead = cachedReadAction(hook.memoizedState, visited);
          hook = hook.next;
        }
        fiber = committedFiber(fiber.return, fiberCache);
      }
      if (markRead) break;
    }
    if (!markRead) return { available: false, failedIDs: threadIDs };
    const failedIDs = [];
    threadIDs.forEach((threadID) => {
      try { markRead({ conversationId: threadID, hostId: 'local' }); }
      catch { failedIDs.push(threadID); }
    });
    return { available: true, failedIDs };
  }

  function showToast({ message, kind }) {
    // Sonner only renders its list once there is a toast. Start at the persistent portal.
    const viewport = document.querySelector('.codex-toast-area');
    const cache = new Map();
    for (let fiber = committedFiber(reactFiber(viewport), cache); fiber; fiber = committedFiber(fiber.return, cache)) {
      const toaster = fiber.memoizedProps?.toaster;
      if (typeof toaster?.registerViewport !== 'function'
          || typeof toaster.info !== 'function'
          || typeof toaster.success !== 'function'
          || typeof toaster.warning !== 'function') continue;
      try {
        const method = { progress: 'info', success: 'success', error: 'warning' }[kind];
        return toaster[method](message, { duration: kind === 'success' ? 3 : 0 });
      } catch {
        return null;
      }
    }
    return null;
  }

  function composer(promptDialogID = 'codex-dashboard-prompt-library-dialog') {
    return composerSelectors.flatMap((selector) => [...document.querySelectorAll(selector)])
      .find((element) => (
        !element.closest(`#${promptDialogID}, #${dashboardElements.elementIDs.todoPage}, #${dashboardElements.elementIDs.reviewPage}`)
          && element.getClientRects().length > 0
      ));
  }

  function hasMountedComposer() {
    return Boolean(isVisible(composer())
      || [...document.querySelectorAll('[data-composer-body]')].some(isVisible));
  }

  function hasComposerInsertionContract() {
    const editor = composer();
    return Boolean(editor && (editor instanceof HTMLTextAreaElement || editor instanceof HTMLInputElement
      || composerEditorView(editor)));
  }

  function composerAddButton(promptDialogID = 'codex-dashboard-prompt-library-dialog') {
    const activeComposer = composer(promptDialogID);
    if (!activeComposer) return null;
    const candidates = composerAddButtonSelectors
      .flatMap((selector) => [...document.querySelectorAll(selector)])
      .filter((button) => (
        !button.closest(`#${promptDialogID}`) && button.getClientRects().length > 0
      ));
    let container = activeComposer.parentElement;
    while (container && container !== document.body) {
      const nearbyButton = candidates.find((button) => container.contains(button));
      if (nearbyButton) return nearbyButton;
      container = container.parentElement;
    }
    return null;
  }

  function localModelCatalogQuery() {
    // Read the same React Query catalog as Codex's own model picker.
    for (const fiber of parentFibers(sidebar() || document.querySelector('[data-composer-body]'))) {
      for (const scope of fiber.updateQueue?.memoCache?.data?.flat() ?? []) {
        const queries = scope?.queryClient?.getQueryCache?.().getAll() ?? [];
        const catalogs = queries.filter(query => {
          const [domain, operation, host, , ...options] = query.queryKey;
          return domain === 'models' && operation === 'list' && host === 'local' && query.isActive()
            && !options.includes('page');
        });
        const catalog = catalogs.find(query => !query.queryKey.slice(4).some(
          option => option?.modelProvider && option.modelProvider !== 'openai',
        )) ?? (catalogs.length === 1 ? catalogs[0] : null);
        if (catalog) return catalog;
      }
    }
    return null;
  }

  function composerEditorView(composerElement) {
    const host = composerElement?.parentElement;
    for (const fiber of parentFibers(host)) {
      const props = fiber.pendingProps || fiber.memoizedProps;
      const view = props?.composerController?.view;
      if (
        view?.dom === composerElement
          && typeof view.focus === 'function'
          && typeof view.dispatch === 'function'
          && typeof view.state?.tr?.replaceSelection === 'function'
          && typeof view.state?.schema?.nodes?.paragraph?.create === 'function'
      ) return view;
    }
    return null;
  }

  function modelPickerTrigger(promptDialogID = 'codex-dashboard-prompt-library-dialog') {
    const activeComposer = composer(promptDialogID);
    let container = activeComposer?.parentElement;
    while (container && container !== document.body) {
      const trigger = [...container.querySelectorAll('[data-composer-navigation-target="reasoning"]')]
        .find(isVisible);
      if (trigger) return trigger;
      container = container.parentElement;
    }
    return [...document.querySelectorAll('[data-composer-navigation-target="reasoning"]')].find(isVisible) || null;
  }

  function modelPicker() {
    return [...document.querySelectorAll('[data-model-picker-view]')]
      .find((picker) => isVisible(picker) && !picker.closest('[hidden], [inert], [aria-hidden="true"]')) || null;
  }

  async function probeModelPickerControls(timeout = 1200) {
    const trigger = modelPickerTrigger();
    if (!trigger) return 'missing-trigger';
    // While the catalog loads, Codex renders a disabled button at the same
    // navigation target as the real picker. It cannot open a menu yet.
    if (trigger.matches(':disabled, [aria-disabled="true"], [aria-busy="true"]')) return 'pending';
    const waitFor = (value) => domUtils.waitFor(value, { timeout, interval: 25 });
    const isExpanded = () => trigger.getAttribute('aria-expanded') === 'true'
      || trigger.dataset.state === 'open';
    const wasExpanded = isExpanded();
    try {
      if (!wasExpanded) {
        trigger.dispatchEvent(new PointerEvent('pointerdown', {
          bubbles: true, button: 0, pointerType: 'mouse',
        }));
        trigger.click();
      }
      let result = 'missing-menu';
      await waitFor(() => {
        if (modelPickerTrigger() !== trigger) {
          result = 'pending';
          return true;
        }
        const picker = modelPicker();
        if (!picker) result = 'missing-menu';
        else if (!picker.querySelector('[data-model-picker-view-toggle]')) result = 'missing-view-toggle';
        else if (!picker.querySelector('[data-reasoning-slider]')) result = 'missing-reasoning-slider';
        else if (!COMPOSER_PRESET_SCHEMA.reasoningEfforts.includes(trigger.dataset.selectedReasoningEffort)) {
          result = 'unsupported-reasoning-effort';
        } else result = 'compatible';
        return result === 'compatible';
      });
      return result;
    } finally {
      if (!wasExpanded && isExpanded() && modelPickerTrigger() === trigger) {
        modelPicker()?.dispatchEvent(new KeyboardEvent('keydown', {
          key: 'Escape', code: 'Escape', bubbles: true,
        }));
        await waitFor(() => !isExpanded());
      }
    }
  }

  // Codex keeps command values on the React menu items, independent of
  // translated labels. Only accept commands from the same native menu.
  function commitCommands(dialog) {
    const groups = dialog.querySelectorAll('[data-cmdk-root] > [role="group"][data-codex-shortcut-capture]');
    const root = groups.length === 1 ? groups[0] : null;
    const commands = new Map();
    let menu;
    for (const item of root?.querySelectorAll('button[cmdk-item]') ?? []) {
      const props = [...parentFibers(item)].map(fiber => fiber.memoizedProps)
        .find(props => props?.menu && typeof props.onSelect === 'function');
      if (!props || (menu && props.menu !== menu) || commands.has(props.value)) {
        return { root, commands, compatible: false };
      }
      menu = props.menu;
      commands.set(props.value, item);
    }
    const compatible = commands.size === 3 && ['commit', 'commit-and-push', 'push'].every(value => commands.has(value));
    return { root, commands, compatible };
  }

  function commitMessageField(dialog) {
    for (const field of dialog.querySelectorAll('textarea')) {
      const props = [...parentFibers(field)].map(fiber => fiber.memoizedProps)
        .find(props => typeof props?.onValueChange === 'function' && typeof props.onCheckedChange === 'function'
          && typeof props.checked === 'boolean' && typeof props.value === 'string');
      if (props && !field.disabled && props.value === field.value) return props;
    }
    return null;
  }

  // The repository picker can select a different checkout from the chat.
  function pushControls() {
    for (const dialog of document.querySelectorAll('[role="dialog"]')) {
      if (!isVisible(dialog)) continue;
      const props = [...parentFibers(dialog)].map(fiber => fiber.memoizedProps)
        .find(props => typeof props?.open === 'boolean'
          && typeof props.enablePushActions === 'boolean'
          && typeof props.onOpenChange === 'function'
          && props.target && typeof props.target.root === 'string');
      const { root, commands, compatible } = commitCommands(dialog);
      if (!props) {
        if (commands.has('commit-and-push')) return { compatible: false, unsupported: true };
        continue;
      }
      if (!props.open || !props.enablePushActions) continue;
      return {
        dialog, root, commands,
        compatible: compatible && props.target.root.startsWith('/') && typeof props.conversationId === 'string',
        threadID: props.conversationId,
        path: props.target.root,
        local: props.target.hostConfig?.id === 'local',
        hostConfig: props.target.hostConfig,
      };
    }
    return null;
  }

  function pushControlHostAttribute(item, name) {
    // React may change a disabled state to the same value we temporarily applied.
    // Prefer its current rendered props when restoring, including that case.
    const props = reactFiber(item)?.memoizedProps;
    if (!props || !Object.hasOwn(props, name)) return undefined;
    return props[name] == null ? null : String(props[name]);
  }

  const chatHeaderSelector = '[data-app-shell-header-toolbar], [data-app-shell-header-slot="end"]';

  function chatHeaderActionsHost() {
    const composerID = activeComposerThreadID();
    if ((!composerID || composerID.startsWith('client-new-thread:')) && activeComposerProjectID()) {
      // Blank project chats have an end slot but no Share or Summary buttons.
      return [...document.querySelectorAll('[data-app-shell-header-slot="end"] [data-app-shell-header-slot-content]')]
        .find(element => isVisible(element) && !element.closest('[aria-hidden="true"], [inert]')) || null;
    }
    const button = summaryToggle();
    if (!button) return null;
    const header = button.closest(chatHeaderSelector);
    const slot = button.closest('[data-app-shell-header-slot-content]');
    if (slot && header.contains(slot)) return slot;
    const controlGroup = button.closest('[data-control-group]');
    return controlGroup && controlGroup !== header && header.contains(controlGroup)
      ? controlGroup.parentElement : button.parentElement;
  }

  function summaryToggle() {
    return [...document.querySelectorAll('button[data-thread-summary-panel-toggle]')]
      .find(button => button.closest(chatHeaderSelector) && isVisible(button)
        && !button.closest('[aria-hidden="true"], [inert]'));
  }

  // Summary panels for other chats remain mounted, including while hidden.
  // Match the native Git scope to the selected chat before reading callbacks.
  function headerGitContext() {
    const containsElement = (element, matches, depth = 0) => {
      if (!element || depth > 8) return false;
      if (Array.isArray(element)) return element.some(child => containsElement(child, matches, depth + 1));
      return Boolean(element.props && (matches(element.props)
        || containsElement(element.props.children, matches, depth + 1)));
    };
    const isCancelWorkflow = props => props.id === 'localConversation.gitActions.cancelWorkflow';
    // Codex renders the normal Commit and Push items inside a component. Its
    // menu children hold that component's props, not the rendered labels.
    const isBranchActions = props => typeof props.onSwitchBranch === 'function'
      && Object.hasOwn(props, 'branchState')
      && Object.hasOwn(props, 'commitBlockedReason') && Object.hasOwn(props, 'pushBlockedReason');
    const threadID = selectedThreadID();
    if (!threadID) return null;
    const isSelectedScope = props => props?.surface === 'summary-panel'
      && props.conversationId === threadID
      && typeof props.target?.root === 'string'
      && props.target.root.startsWith('/')
      && props.target.hostId === 'local' && props.registerCommands === true;
    for (const button of document.querySelectorAll(
      '[data-summary-panel-variant] button[data-slot="thread-summary-panel-item-trigger"]',
    )) {
      const ancestors = [...parentFibers(button)];
      const scopeFiber = ancestors.find(fiber => isSelectedScope(fiber.memoizedProps));
      if (!scopeFiber) continue;
      const scope = scopeFiber.memoizedProps;
      const trigger = button.closest('[aria-haspopup="menu"]');
      const menu = trigger && ancestors.find(({ memoizedProps: props }) =>
        props?.triggerButton && typeof props.open === 'boolean'
        && typeof props.onOpenChange === 'function'
        && containsElement(props.children, item => isBranchActions(item) || isCancelWorkflow(item)),
      )?.memoizedProps;
      if (menu) {
        const workflowRunning = containsElement(menu.children, isCancelWorkflow);
        return { threadID: scope.conversationId, path: scope.target.root, hostID: scope.target.hostId, trigger, menu, workflowRunning };
      }
      // A checkout can register the Commit command without listing it in the
      // summary menu, whether or not the summary has loaded its Git status.
      // The summary scope renders its command component before the menu row,
      // under context providers. Stay on that branch so another checkout's
      // registration cannot be used.
      let summary = scopeFiber.child;
      while (summary && !(summary.memoizedProps?.surface === scope.surface
        && typeof summary.memoizedProps.deferGitQueries === 'boolean'
        && summary.memoizedProps.registerCommands === true)) {
        summary = summary.child;
      }
      const registrar = summary?.child;
      if (!registrar || registrar.memoizedProps?.deferQueries !== summary.memoizedProps.deferGitQueries) continue;
      // Read this checkout's registration. A window-wide command could route to
      // another mounted chat, and the full Git command can push without a dialog.
      const lastEffect = registrar.child?.updateQueue?.lastEffect;
      if (!lastEffect) continue;
      for (let effect = lastEffect.next; effect; effect = effect.next) {
        const deps = effect.deps;
        if (deps?.[3] === 'git.commit' && typeof deps[2] === 'function') {
          return {
            threadID: scope.conversationId, path: scope.target.root, hostID: scope.target.hostId,
            openCommitDialog: deps[1] === true && typeof effect.inst?.destroy === 'function'
              ? () => deps[2](undefined, 'toolbar') : null,
          };
        }
        if (effect === lastEffect) break;
      }
    }
    return null;
  }

  function gitActionsMenu(trigger) {
    const menuID = trigger.getAttribute('aria-controls');
    const menu = menuID ? document.getElementById(menuID) : null;
    return menu?.getAttribute('role') === 'menu' && isVisible(menu) ? menu : null;
  }

  function gitActionMenuItem(menu, label) {
    return [...menu.querySelectorAll('[role="menuitem"]')].find((item) => (
      isVisible(item)
        && !item.disabled
        && item.getAttribute('aria-disabled') !== 'true'
        && item.textContent.trim() === label
    )) || null;
  }

  return {
    hasHostSpeechInput,
    hasActiveSpeechInput,
    sidebar,
    navigation,
    profileMenu,
    usageResetAction,
    profileMenuTrigger,
    profileMenuAccountAnchor,
    threadRows,
    sidebarThreads,
    projects,
    sidebarProjects,
    startProjectChat,
    threadRow,
    isThreadSelected,
    activeComposerThreadID,
    selectedThreadID,
    activeComposerExplicitlyHasNoProject,
    activeComposerProjectID,
    activeComposerProject,
    scheduledNotifications,
    markScheduledRead,
    threadUnreadStates,
    markThreadsRead,
    showToast,
    composer,
    hasMountedComposer,
    hasComposerInsertionContract,
    composerAddButton,
    localModelCatalogQuery,
    composerEditorView,
    modelPickerTrigger,
    modelPicker,
    localAppServerClient,
    probeModelPickerControls,
    commitMessageField,
    pushControls,
    pushControlHostAttribute,
    chatHeaderSelector,
    chatHeaderActionsHost,
    summaryToggle,
    headerGitContext,
    gitActionsMenu,
    gitActionMenuItem,
  };
})();
