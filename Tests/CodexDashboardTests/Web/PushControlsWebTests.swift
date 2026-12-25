import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class PushControlsWebTests: SerializedDashboardWebTestCase {

    private func fixture(dialogOpen: Bool = true, prefetchProject: Bool = false) async throws -> WKWebView {
        try await DashboardWebTestHarness.mountedWebView(html: """
        <!doctype html><html><body>
        <aside role="navigation"><button class="sidebar-item">New chat</button>
          <div data-app-action-sidebar-project-row data-app-action-sidebar-project-id="project">Project</div>
        </aside>
        <div data-app-shell-header-slot="end">
          <div data-app-shell-header-slot-content>Chat controls</div>
        </div>
        <main><div id="composer"><textarea placeholder="Do anything"></textarea></div></main>
        <div role="dialog" id="commit-dialog"><div class="command-menu-dialog">
          <div data-cmdk-root><div role="group" data-codex-shortcut-capture><input id="message">
            <button cmdk-item id="commit" data-selected="false">Commit</button>
            <button cmdk-item id="commit-and-push" data-selected="true">Commit and push</button>
            <button cmdk-item id="push" aria-disabled="true" data-disabled="true">Push</button>
          </div></div>
        </div></div>
        <script>
          window.activeProps = { conversationId: 'thread' };
          if (\(prefetchProject)) {
            activeProps.conversationId = 'client-new-thread:project';
            activeProps.selectedProject = { type: 'local', projectId: 'project' };
            document.querySelector('[data-app-action-sidebar-project-row]').__reactFiber$test = {
              memoizedProps: { group: { projectId: 'project', projectKind: 'local', path: '/tmp/repository' } },
            };
          }
          document.getElementById('composer').__reactFiber$test = { memoizedProps: activeProps };
          window.modalProps = { open: \(dialogOpen), conversationId: activeProps.conversationId, enablePushActions: true,
            onOpenChange() {}, target: { root: '/tmp/repository', hostConfig: { id: 'local' } } };
          document.getElementById('commit-dialog').__reactFiber$test = { memoizedProps: modalProps };
          window.remoteRequests = [];
          window.electronBridge = { connectGitWorker() {} };
          window.gitClient = {
            request({ method, params, signal }) {
              return new Promise((resolve, reject) => {
                const request = { method, params, signal, resolve, reject };
                remoteRequests.push(request);
                window.lastRemoteRequest = request;
                signal.addEventListener('abort', () => reject(signal.reason), { once: true });
              });
            }
          };
          window.flushGit = () => new Promise(resolve => setTimeout(resolve, 0));
          window.respondRemote = async (value, request = lastRemoteRequest, override = {}) => {
            if (value === null) request.reject(new Error('Unavailable'));
            else request.resolve({ status: 'complete', remotes: value ? [{ name: 'custom' }] : [],
              remotesOmitted: 0, ...override });
            await flushGit();
          };
          window.activations = [];
          const menu = {};
          document.querySelectorAll('[cmdk-item]').forEach(item => {
            item.__reactFiber$test = { memoizedProps: {}, return: {
              memoizedProps: { menu, value: item.id, onSelect() {} }
            } };
            item.addEventListener('click', () => activations.push(item.id));
          });
          document.querySelector('[data-cmdk-root]').addEventListener('keydown', e => {
            if (e.key === 'Enter') activations.push('keyboard');
          });
        </script></body></html>
        """, mockGitClient: true)
    }

    func testBlankChatHonorsCheckoutBlock() async throws {
        let webView = try await fixture(dialogOpen: false, prefetchProject: true)
        _ = try await webView.callAsyncJavaScript("""
          document.getElementById('commit-dialog').remove();
          await respondRemote(true);
        """, arguments: [:], in: nil, contentWorld: .page)
        try await DashboardWebTestHarness.waitForJavaScript(
            "remoteRequests.some(r => r.method === 'branch-ahead-count')", in: webView)
        _ = try await webView.evaluateJavaScript("""
          remoteRequests.find(r => r.method === 'status-summary').resolve({
            type: 'success', stagedCount: 0, unstagedCount: 1, untrackedCount: 0
          });
          remoteRequests.find(r => r.method === 'branch-ahead-count').resolve({ commitsAhead: 1 });
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelectorAll('[data-git-action]:enabled').length === 3", in: webView)
        for blocked in [true, false] {
            let payload = try DashboardWebTestHarness.snapshotPayload(for: [
                .fixture(id: "other", checkoutPath: "/tmp/other", gitActionsBlockedUntilCompletion: true),
                .fixture(id: "existing", checkoutPath: "/tmp/repository", gitActionsBlockedUntilCompletion: blocked),
            ])
            let disabled = try await webView.evaluateJavaScript("""
              window.__codexDashboard.applyThreads((\(payload)).threads);
              document.querySelectorAll('[data-git-action]:disabled').length
            """) as? Int
            XCTAssertEqual(disabled, blocked ? 3 : 0)
        }
    }

    func testProjectToolbarPrefetchDisablesPushOnOpeningAndReusesPendingRequest() async throws {
        for replyBeforeOpening in [true, false] {
            let webView = try await fixture(dialogOpen: false, prefetchProject: true)
            let immediate = try await webView.callAsyncJavaScript("""
              const requested = remoteRequests.length;
              if (\(replyBeforeOpening)) await respondRemote(false);
              modalProps.open = true;
              window.__codexDashboard.readPushControls();
              const disabledOnOpening = document.querySelectorAll('[data-dashboard-no-remote]').length;
              if (!\(replyBeforeOpening)) await respondRemote(false);
              const disabledAfterReply = document.querySelectorAll('[data-dashboard-no-remote]').length;
              await flushGit();
              const requests = remoteRequests.length;
              window.__codexDashboard.destroy();
              return [requested, lastRemoteRequest.params.cwd, disabledOnOpening, disabledAfterReply, requests];
            """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
            let values = try XCTUnwrap(immediate)
            XCTAssertEqual(values[0] as? Int, 1)
            XCTAssertEqual(values[1] as? String, "/tmp/repository")
            XCTAssertEqual(values[2] as? Int, replyBeforeOpening ? 2 : 0)
            XCTAssertEqual(values[3] as? Int, 2)
            // Completed prefetches are revalidated. In-flight requests are reused.
            XCTAssertEqual(values[4] as? Int, replyBeforeOpening ? 2 : 1)
        }
    }

    func testProjectToolbarPrefetchCannotDisableAnotherRepository() async throws {
        let webView = try await fixture(dialogOpen: false, prefetchProject: true)
        let result = try await webView.callAsyncJavaScript("""
          const prefetch = lastRemoteRequest;
          modalProps.target.root = '/tmp/another-repository';
          modalProps.open = true;
          window.__codexDashboard.readPushControls();
          await respondRemote(false, prefetch);
          const staleDisabled = document.querySelectorAll('[data-dashboard-no-remote]').length;
          await flushGit();
          await respondRemote(true);
          const currentDisabled = document.querySelectorAll('[data-dashboard-no-remote]').length;
          window.__codexDashboard.destroy();
          return [staleDisabled, currentDisabled,
            prefetch.signal.aborted,
            lastRemoteRequest.params.cwd];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 0)
        XCTAssertEqual(values[1] as? Int, 0)
        XCTAssertEqual(values[2] as? Bool, true)
        XCTAssertEqual(values[3] as? String, "/tmp/another-repository")
    }

    func testDialogRequestsMetadataImmediatelyAndBlocksOnlyPushAfterReply() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          // No dashboard read/poll is needed to issue or apply this request.
          const requestsAtMount = remoteRequests.length;
          await respondRemote(false);
          document.querySelector('#commit-and-push').click();
          document.querySelector('#push').click();
          document.getElementById('message').dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', metaKey: true, bubbles: true }));
          document.querySelector('#commit').click();
          return [requestsAtMount, lastRemoteRequest.method, lastRemoteRequest.params.cwd,
            document.querySelectorAll('[data-dashboard-no-remote]').length, activations.join(',')];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 1)
        XCTAssertEqual(values[1] as? String, "git-context")
        XCTAssertEqual(values[2] as? String, "/tmp/repository")
        XCTAssertEqual(values[3] as? Int, 2)
        XCTAssertEqual(values[4] as? String, "commit")
    }

    func testReopeningUsesFreshCacheImmediatelyAndRevalidatesRemoteAdded() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          modalProps.open = false;
          window.__codexDashboard.readPushControls();
          modalProps.open = true;
          window.__codexDashboard.readPushControls();
          const cached = document.querySelectorAll('[data-dashboard-no-remote]').length;
          await flushGit();
          await respondRemote(true);
          return [cached, remoteRequests.length,
            document.querySelector('#commit-and-push').getAttribute('aria-disabled'),
            document.querySelector('#push').getAttribute('aria-disabled')];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 2)
        XCTAssertEqual(values[1] as? Int, 2)
        XCTAssertTrue(values[2] is NSNull)
        XCTAssertEqual(values[3] as? String, "true")
    }

    func testExpiredCacheIsNotAppliedAndUnreadableMetadataRaisesWarning() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          const now = Date.now(); Date.now = () => now + 6000;
          modalProps.open = false; window.__codexDashboard.readPushControls();
          modalProps.open = true; window.__codexDashboard.readPushControls();
          const expired = document.querySelectorAll('[data-dashboard-no-remote]').length;
          await flushGit();
          await respondRemote(null);
          return [expired, window.__codexDashboard.readPushControls().state,
            document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 0)
        XCTAssertEqual(values[1] as? String, "remote-unavailable")
        XCTAssertEqual(values[2] as? Int, 0)
    }

    func testRepositorySwitchRejectsOldReplyAndRemoteHostsAreExcluded() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          const old = lastRemoteRequest;
          modalProps.target.root = '/tmp/another-repository';
          window.__codexDashboard.readPushControls();
          await respondRemote(false, old);
          const stale = document.querySelectorAll('[data-dashboard-no-remote]').length;
          await respondRemote(false);
          const current = document.querySelectorAll('[data-dashboard-no-remote]').length;
          modalProps.target.hostConfig.id = 'remote-machine';
          const remote = window.__codexDashboard.readPushControls();
          return [stale, current, remote.path, document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 0)
        XCTAssertEqual(values[1] as? Int, 2)
        XCTAssertTrue(values[2] is NSNull)
        XCTAssertEqual(values[3] as? Int, 0)
    }

    func testCommandIdentitySurvivesReorderingAndRejectsMixedMenus() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          const push = document.getElementById('push');
          const commit = document.getElementById('commit');
          push.parentElement.prepend(push);
          commit.textContent = 'Valider';
          await respondRemote(false);
          const state = window.__codexDashboard.readPushControls().state;
          commit.click();
          push.click();
          push.__reactFiber$test.return.memoizedProps.menu = {};
          const changed = window.__codexDashboard.readPushControls().state;
          return [state, activations.join(','), changed, document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "compatible")
        XCTAssertEqual(values[1] as? String, "commit")
        XCTAssertEqual(values[2] as? String, "incompatible")
        XCTAssertEqual(values[3] as? Int, 0)
    }

    func testChangedControlsAndTeardownRestoreHostStates() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          document.querySelector('#push').__reactFiber$test.return.memoizedProps.value = 'new-push-command';
          const changed = window.__codexDashboard.readPushControls();
          const restored = document.querySelectorAll('[data-dashboard-no-remote]').length;
          window.__codexDashboard.destroy();
          return [changed.state, restored, window.__codexDashboard === undefined];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "incompatible")
        XCTAssertEqual(values[1] as? Int, 0)
        XCTAssertEqual(values[2] as? Bool, true)
    }

    func testRestorationPreservesNewDisabledStateRenderedByCodex() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          const item = document.querySelector('#commit-and-push');
          item.__reactFiber$test.memoizedProps = { 'aria-disabled': true, 'data-disabled': true };
          window.__codexDashboard.destroy();
          return [item.getAttribute('aria-disabled'), item.getAttribute('data-disabled'), item.hasAttribute('data-dashboard-no-remote')];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "true")
        XCTAssertEqual(values[1] as? String, "true")
        XCTAssertEqual(values[2] as? Bool, false)
    }

    func testChangedTargetContractIsReportedWithoutModifyingControls() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          delete modalProps.target;
          return [window.__codexDashboard.readPushControls().state,
            document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "incompatible")
        XCTAssertEqual(values[1] as? Int, 0)
    }

    func testChatSwitchCancelsRequestAndRejectsPendingReply() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          const old = lastRemoteRequest;
          activeProps.conversationId = 'other-thread';
          window.__codexDashboard.readPushControls();
          await respondRemote(false, old);
          return [old.signal.aborted,
            document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Bool, true)
        XCTAssertEqual(values[1] as? Int, 0)
    }

    func testMissingWorkerChannelLeavesControlsAloneAndReportsWarning() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          delete electronBridge.connectGitWorker;
          modalProps.target.root = '/tmp/new-repository';
          return [window.__codexDashboard.readPushControls().state,
            document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "remote-unavailable")
        XCTAssertEqual(values[1] as? Int, 0)
    }

    func testTimedOutWorkerReplyIsIgnoredAndTeardownCancelsRequests() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.__codexDashboard.readPushControls().state === 'remote-unavailable'", in: webView, timeout: .seconds(4))
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false);
          const afterTimeout = document.querySelectorAll('[data-dashboard-no-remote]').length;
          modalProps.target.root = '/tmp/new-repository';
          window.__codexDashboard.readPushControls();
          await flushGit();
          const pending = lastRemoteRequest;
          window.__codexDashboard.destroy();
          return [afterTimeout, window.__codexDashboard === undefined, pending.signal.aborted];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 0)
        XCTAssertEqual(values[1] as? Bool, true)
        XCTAssertEqual(values[2] as? Bool, true)
    }

    func testOmittedRemotesCannotBeMistakenForNoRemote() async throws {
        let webView = try await fixture()
        let result = try await webView.callAsyncJavaScript("""
          await respondRemote(false, lastRemoteRequest, { status: 'partial', remotesOmitted: 1 });
          return [window.__codexDashboard.readPushControls().state,
            document.querySelectorAll('[data-dashboard-no-remote]').length];
        """, arguments: [:], in: nil, contentWorld: .page) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? String, "remote-unavailable")
        XCTAssertEqual(values[1] as? Int, 0)
    }
}
