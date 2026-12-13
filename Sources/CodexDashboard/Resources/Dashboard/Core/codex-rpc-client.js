const codexRPCClient = (() => {
  const pending = new Map();
  const methods = new Set(['model/list', 'project/list', 'project/create', 'project/update', 'project/delete', 'thread/start', 'thread/resume', 'thread/unsubscribe', 'thread/name/set', 'turn/start', 'turn/interrupt', 'thread/read', 'thread/turns/list', 'thread/items/list']);
  function receive(event) {
    const message = event.data;
    if (message?.type !== 'mcp-response' || message.hostId !== 'local') return;
    const entry = pending.get(message.message?.id);
    if (entry) entry.finish(message.message);
  }
  window.addEventListener('message', receive);
  async function request({ method, params }) {
    if (method === 'model/list' && params?.cursor == null) {
      const catalog = codexUIContracts.localModelCatalogQuery();
      if (catalog) {
        try {
          const cached = catalog.state.data;
          const result = cached && !catalog.isStale()
            ? cached : await catalog.fetch(undefined, { cancelRefetch: false });
          if (Array.isArray(result?.data) && result.nextCursor == null) {
            return JSON.stringify({ result });
          }
        } catch (error) {
          return JSON.stringify({ error: { message: String(error?.message || error) } });
        }
      }
    }
    if (!methods.has(method) || typeof window.electronBridge?.sendMessageFromView !== 'function') {
      return JSON.stringify({ error: { message: 'The Codex connection is unavailable.' } });
    }
    const id = `dashboard-rpc-${crypto.randomUUID()}`;
    return new Promise((resolve) => {
      const finish = (message) => {
        if (!pending.has(id)) return;
        clearTimeout(pending.get(id).timer);
        pending.delete(id);
        resolve(JSON.stringify(message));
      };
      const fail = (error) => finish({ error: { message: String(error?.message || error) } });
      const timer = setTimeout(() => fail('Codex did not acknowledge the request. Check the result before retrying.'), 20000);
      pending.set(id, { finish, timer });
      Promise.resolve().then(() => window.electronBridge.sendMessageFromView({
        type: 'mcp-request', hostId: 'local', request: { id, method, params },
      })).catch(fail);
    });
  }
  function destroy() {
    window.removeEventListener('message', receive);
    [...pending.values()].forEach(entry => entry.finish({ error: { message: 'Dashboard disconnected. The request will not be repeated automatically.' } }));
  }
  return { request, destroy };
})();
