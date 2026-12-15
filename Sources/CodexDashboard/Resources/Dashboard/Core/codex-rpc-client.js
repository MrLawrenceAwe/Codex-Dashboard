function createCodexRPCClient(loadClient = codexUIContracts.localAppServerClient) {
  const pending = new Set();
  let destroyed = false;
  const methods = new Set(['model/list', 'project/list', 'project/create', 'project/update', 'project/delete', 'thread/start', 'thread/resume', 'thread/unsubscribe', 'thread/name/set', 'turn/start', 'turn/interrupt', 'thread/read', 'thread/turns/list', 'thread/items/list']);
  const unavailable = 'The Codex connection is unavailable.';
  const disconnected = 'Dashboard disconnected. The request will not be repeated automatically.';
  const errorResponse = error => JSON.stringify({ error: { message: String(error?.message || error) } });

  async function request({ method, params }) {
    if (destroyed) return errorResponse(disconnected);
    if (!methods.has(method)) return errorResponse(unavailable);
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
          return errorResponse(error);
        }
      }
    }
    const controller = new AbortController();
    pending.add(controller);
    try {
      const client = await loadClient();
      if (controller.signal.aborted) return errorResponse(disconnected);
      if (!client) return errorResponse(unavailable);
      const result = await client.sendRequest(method, params, { timeoutMs: 20000 }, controller.signal);
      return JSON.stringify({ result });
    } catch (error) {
      return errorResponse(controller.signal.aborted ? disconnected : error);
    } finally {
      pending.delete(controller);
    }
  }

  function destroy() {
    destroyed = true;
    for (const controller of pending) controller.abort();
  }
  return { request, destroy };
}
