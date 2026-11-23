function createGitWorker() {
  const pending = new Map();
  let unsubscribe;
  let destroyed = false;

  function receive(message) {
    if (message?.type !== 'worker-response' || message.workerId !== 'git') return;
    pending.get(message.response?.id)?.receive(message.response);
  }

  function isAvailable() {
    if (destroyed || typeof window.electronBridge?.sendWorkerMessageFromView !== 'function') return false;
    try {
      unsubscribe ??= window.electronBridge.subscribeToWorkerMessages?.('git', receive);
    } catch {
      return false;
    }
    return Boolean(unsubscribe);
  }

  function send(path, method, params, { operationSource, timeout, timeoutMessage }, complete) {
    if (!isAvailable()) {
      complete(new Error(destroyed ? 'Dashboard disconnected.' : 'Codex’s Git worker is unavailable.'));
      return;
    }
    const id = `dashboard-git-${crypto.randomUUID()}`;
    const bridge = window.electronBridge;
    function clearRequest() {
      if (!pending.delete(id)) return false;
      clearTimeout(timer);
      return true;
    }
    function finish(error, value) {
      if (clearRequest()) complete(error, value);
    }
    function cancel() {
      if (!clearRequest()) return false;
      try {
        Promise.resolve(bridge.sendWorkerMessageFromView('git', {
          type: 'worker-request-cancel', workerId: 'git', id,
        })).catch(() => {});
      } catch { /* The host may already be disconnected. */ }
      return true;
    }
    function cancelWithError(error) {
      if (cancel()) complete(error);
    }
    const timer = setTimeout(() => cancelWithError(new Error(timeoutMessage)), timeout);
    pending.set(id, {
      receive(response) {
        if (response.method !== method || response.result?.type !== 'ok') {
          finish(new Error(response.result?.error?.message || 'Codex could not complete the Git request.'));
        } else {
          finish(null, response.result.value);
        }
      },
      cancelWithError,
    });
    const request = { id, method, enqueuedAtMs: Date.now(),
      params: { cwd: path, hostConfig: { id: 'local' }, ...params, operationSource } };
    try {
      Promise.resolve(bridge.sendWorkerMessageFromView('git', {
        type: 'worker-request', workerId: 'git', request,
      })).catch(cancelWithError);
    } catch (error) {
      cancelWithError(error);
    }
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
    for (const entry of pending.values()) entry.cancelWithError(error);
    unsubscribe?.();
    unsubscribe = undefined;
  }

  return { isAvailable, send, request, destroy };
}

function gitWorkerResultError(value) {
  if (value?.status !== 'error' && value?.type !== 'error') return null;
  return new Error(value.execOutput?.output || value.error?.message || value.error || value.failureReason || 'Git operation failed.');
}
