async function findCodexGitWorkerClient() {
  const runtime = await loadCodexRendererRuntime();
  if (!runtime?.m) return null;

  // Use Codex's Git client for its MessagePort handshake and cancellation.
  // Match the protocol markers so hashed module and export names can change.
  const modules = Object.keys(runtime.m).filter(id => {
    const source = String(runtime.m[id]);
    return source.includes('codex_desktop:git-worker-port') && source.includes('worker-request-cancel');
  });
  if (modules.length !== 1) return null;
  const [getClient, ...otherExports] = Object.values(runtime(modules[0]));
  if (otherExports.length || typeof getClient !== 'function') return null;
  return getClient('git');
}

function createGitWorker(loadClient = findCodexGitWorkerClient) {
  const pending = new Set();
  let loading;
  let destroyed = false;

  function isAvailable() {
    return !destroyed && typeof window.electronBridge?.connectGitWorker === 'function';
  }

  function send(path, method, params, { operationSource, timeout, timeoutMessage }, complete) {
    const unavailable = 'Codex’s Git worker is unavailable.';
    if (!isAvailable()) {
      complete(new Error(destroyed ? 'Dashboard disconnected.' : unavailable));
      return;
    }

    const controller = new AbortController();
    function clearRequest() {
      if (!pending.delete(cancel)) return false;
      clearTimeout(timer);
      return true;
    }
    function finish(error, value) {
      if (clearRequest()) complete(error, value);
    }
    function cancel(error) {
      if (!clearRequest()) return;
      controller.abort();
      if (error) complete(error);
    }
    const timer = setTimeout(() => cancel(new Error(timeoutMessage)), timeout);
    pending.add(cancel);

    loading ??= Promise.resolve().then(loadClient).then(client => {
      if (typeof client?.request !== 'function') throw new Error(unavailable);
      return client;
    }).catch(error => {
      loading = undefined;
      throw error;
    });

    const signal = controller.signal;
    loading.then(client => {
      if (signal.aborted) return;
      return client.request({
        method, params: { cwd: path, hostConfig: { id: 'local' }, ...params, operationSource }, signal,
      });
    }).then(value => finish(null, value), finish);
    return cancel;
  }

  function request(path, method, params, options) {
    return new Promise((resolve, reject) => {
      send(path, method, params, options, (error, value) => {
        if (error) reject(error);
        else resolve(value);
      });
    });
  }

  function destroy() {
    destroyed = true;
    const error = new Error('Dashboard disconnected. Check repository status before retrying.');
    for (const cancel of pending) cancel(error);
  }

  return { isAvailable, send, request, destroy };
}

function gitWorkerResultError(value) {
  if (value?.status !== 'error' && value?.type !== 'error') return null;
  return new Error(value.execOutput?.output || value.error?.message || value.error || value.failureReason || 'Git operation failed.');
}
