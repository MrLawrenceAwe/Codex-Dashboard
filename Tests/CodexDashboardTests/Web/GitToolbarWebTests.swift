import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class GitToolbarWebTests: SerializedDashboardWebTestCase {
    func testRestoredProjectChatKeepsGitActionsWhenComposerProjectIsNull() async throws {
        let webView = try await fixture(restoredProject: true)
        let labels = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('#header-actions .dashboard-git-toolbar button')].map(button => button.textContent)
        """) as? [String]
        XCTAssertEqual(labels, ["Commit", "Commit & push", "Push"])

        var unassigned = ThreadSummary.fixture(id: "current", checkoutPath: "/tmp/current")
        unassigned.projectID = nil
        unassigned.projectGroupPath = nil
        unassigned.sharesGroupRepository = false
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [unassigned])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
        let removed = try await webView.evaluateJavaScript("!document.querySelector('.dashboard-git-toolbar')") as? Bool
        XCTAssertEqual(removed, true)
    }

    func testPinnedSummaryHeaderShowsGitActionsForRestoredProjectChat() async throws {
        let webView = try await fixture(restoredProject: true, pinnedSummary: true)
        let labels = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('#header-actions .dashboard-git-toolbar button')].map(button => button.textContent)
        """) as? [String]
        XCTAssertEqual(labels, ["Commit", "Commit & push", "Push"])
        let compatibility = try await webView.evaluateJavaScript("window.__codexDashboard.readGitToolbar()") as? String
        XCTAssertEqual(compatibility, "compatible")
    }

    func testCompatibilityRetriesMountWhenGitCommandsRegisterWithoutDOMChanges() async throws {
        let webView = try await fixture(pinnedSummary: true)
        let absent = try await webView.evaluateJavaScript("""
        window.gitScope = document.getElementById('current-git').__reactFiber$test.return.return.memoizedProps;
        window.gitScope.registerCommands = false;
        window.__codexDashboard.applyThreads([]);
        !document.querySelector('.dashboard-git-toolbar')
        """) as? Bool
        XCTAssertEqual(absent, true)

        let payload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .uncommittedChanges),
        ])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
        try await DashboardWebTestHarness.waitForJavaScript("window.__codexDashboard.readGitToolbar() === 'missing'", in: webView)
        let state = try await webView.evaluateJavaScript("""
        window.gitScope.registerCommands = true;
        window.__codexDashboard.readGitToolbar()
        """) as? String
        XCTAssertEqual(state, "compatible")
    }

    func testClosedSummaryMountsNativeGitOnDemandAndClosesAfterSelection() async throws {
        let webView = try await fixture()
        let state = try await webView.evaluateJavaScript("""
        window.showCommitDialog = true;
        window.summary = document.getElementById('current-git').closest('[data-summary-panel-variant]');
        document.addEventListener('click', event => {
          if (event.target.id === 'commit') setTimeout(() => window.setWorkflowRunning('current-git', true), 80);
        }, true);
        window.summary.remove();
        window.toggle = document.querySelector('[data-thread-summary-panel-toggle]');
        window.toggle.onclick = () => {
          const open = toggle.getAttribute('aria-pressed') === 'false';
          toggle.setAttribute('aria-pressed', String(open));
          if (open) setTimeout(() => document.body.append(summary), 60);
          else summary.remove();
        };
        window.__codexDashboard.readGitToolbar()
        """) as? String
        XCTAssertEqual(state, "compatible")
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.__codexDashboard.selectedGitThreadID() === 'current' && !document.querySelector('[data-git-action=commit]').disabled",
            in: webView)
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=commit]').click()")
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelector('.dashboard-git-feedback')?.textContent.includes('in progress')", in: webView)
        let locked = try await webView.evaluateJavaScript("""
        document.querySelector('[data-git-action=commit]').click();
        window.actions.length === 1 && summary.isConnected && document.querySelector('[data-git-action=commit]').disabled
        """) as? Bool
        XCTAssertEqual(locked, true)
        _ = try await webView.evaluateJavaScript("window.setWorkflowRunning('current-git', false)")
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'commit' && !summary.isConnected && toggle.getAttribute('aria-pressed') === 'false'",
            in: webView)
    }

    func testOneClickWaitsForSummaryCommandToBecomeReady() async throws {
        let webView = try await fixture(registeredGitCommand: true)
        _ = try await webView.evaluateJavaScript("""
        window.showCommitDialog = true;
        window.panel = document.getElementById('checkout-item').closest('[data-summary-panel-variant]');
        panel.remove();
        window.commitEffect.deps[1] = false;
        window.toggle = document.querySelector('[data-thread-summary-panel-toggle]');
        window.opens = 0;
        toggle.onclick = () => {
          const open = toggle.getAttribute('aria-pressed') === 'false';
          toggle.setAttribute('aria-pressed', String(open));
          if (!open) { panel.remove(); return; }
          window.opens++;
          setTimeout(() => document.body.append(panel), 60);
          setTimeout(() => { window.commitEffect.deps[1] = true; }, 350);
        };
        true
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelector('[data-git-action=commit-and-push]')?.disabled === false", in: webView)
        let pending = try await webView.evaluateJavaScript("""
        const shortcut = document.querySelector('[data-git-action=commit-and-push]');
        shortcut.click();
        shortcut.click();
        shortcut.disabled && !!document.querySelector('.dashboard-git-feedback:not([hidden])')
        """) as? Bool
        XCTAssertEqual(pending, true)
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'commit-and-push' && !panel.isConnected", in: webView)
        let once = try await webView.evaluateJavaScript("window.opens === 1 && window.actions.length === 1") as? Bool
        XCTAssertEqual(once, true)
    }

    func testClosedSummaryRejectsDifferentNativeCheckout() async throws {
        let webView = try await fixture()
        _ = try await webView.evaluateJavaScript("""
        const git = document.getElementById('current-git');
        git.__reactFiber$test.return.return.memoizedProps.target.root = '/tmp/different';
        const panel = git.closest('[data-summary-panel-variant]');
        panel.remove();
        const toggle = document.querySelector('[data-thread-summary-panel-toggle]');
        toggle.onclick = () => {
          toggle.setAttribute('aria-pressed', 'true');
          document.body.append(panel);
        };
        true
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "!document.querySelector('[data-git-action=commit]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=commit]').click()")
        try await DashboardWebTestHarness.waitForJavaScript(
            "panel.isConnected && !document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
        let actions = try await webView.evaluateJavaScript("window.actions.length") as? Int
        XCTAssertEqual(actions, 0)
    }

    func testLegacyFolderGroupedChatShowsGitActionsWithoutExplicitProjectID() async throws {
        let webView = try await fixture(restoredProject: true, pinnedSummary: true)
        var legacy = ThreadSummary.fixture(
            id: "current", checkoutPath: "/tmp/current",
            projectGitStatus: .uncommittedChangesAndUnpushedCommits
        )
        legacy.projectID = nil
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [legacy])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
        let labels = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('#header-actions .dashboard-git-toolbar button')].map(button => button.textContent)
        """) as? [String]
        XCTAssertEqual(labels, ["Commit", "Commit & push", "Push"])
    }

    func testFileChangesBlockActionsAcrossInterruptionUntilSuccessfulCompletion() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        let states: [(ThreadRunState, Bool)] = [(.running, false), (.running, true), (.idle, true), (.running, true), (.idle, false)]
        for (runState, blocked) in states {
            let payload = try DashboardWebTestHarness.snapshotPayload(for: [
                .fixture(id: "current", checkoutPath: "/tmp/current", runState: runState,
                         projectGitStatus: .uncommittedChangesAndUnpushedCommits,
                         gitActionsBlockedUntilCompletion: blocked),
            ])
            _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
            let matchesState = try await webView.evaluateJavaScript("""
            [...document.querySelectorAll('.dashboard-git-toolbar button')].every(button =>
              button.disabled === \(blocked)
                && Number(getComputedStyle(button).opacity) === \(blocked ? "0.4" : "1")
                && (\(blocked)
                  ? getComputedStyle(button).pointerEvents === 'none'
                    && button.parentElement.title.includes('finish without interruption')
                    && button.getAttribute('aria-description') === button.parentElement.title
                  : button.parentElement.title === button.textContent && !button.hasAttribute('aria-description')))
            """) as? Bool
            XCTAssertEqual(matchesState, true)
            if blocked {
                _ = try await webView.evaluateJavaScript("document.querySelectorAll('.dashboard-git-toolbar button').forEach(button => button.click())")
                let actionCount = try await webView.evaluateJavaScript("window.actions.length") as? Int
                XCTAssertEqual(actionCount, 0)
            }
        }
        _ = try await webView.evaluateJavaScript("window.showCommitDialog = true; document.querySelector('[data-git-action=commit]').click()")
        try await DashboardWebTestHarness.waitForJavaScript("window.confirmedAction === 'commit'", in: webView)
        let actionCount = try await webView.evaluateJavaScript("window.actions.length") as? Int
        XCTAssertEqual(actionCount, 1)
    }

    func testDirtyCheckoutWithoutUnpushedCommitsExplainsEachDisabledAction() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .uncommittedChanges,
                     gitActionsBlockedUntilCompletion: true),
        ])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
        let reasons = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('.dashboard-git-toolbar button')]
          .map(button => button.disabled ? button.parentElement.title : '')
        """) as? [String]
        let wait = "Wait for a response working in this checkout to finish without interruption before committing or pushing these files."
        XCTAssertEqual(reasons, [wait, wait, "No unpushed commits."])
    }

    func testUntrackedOnlyCommitSuppliesMessageAndPreservesDraft() async throws {
        for (action, tracked, draft, expected) in [
            ("commit", 0, "", "Add new files to current"),
            ("commit", 1, "", ""),
            ("commit-and-push", 0, "Add project source", "Add project source"),
            ("commit-and-push", 0, "", "Add new files to current"),
        ] {
            let webView = try await fixture()
            try await DashboardWebTestHarness.waitForJavaScript(
                "!document.querySelector('[data-git-action=\(action)]').disabled", in: webView)
            _ = try await webView.evaluateJavaScript("""
            window.showCommitDialog = true;
            window.uncommittedCount = \(tracked);
            window.untrackedCount = 11;
            window.draft = '\(draft)';
            document.querySelector('[data-git-action=\(action)]').click()
            """)
            try await DashboardWebTestHarness.waitForJavaScript("window.confirmedAction === '\(action)'", in: webView)
            let message = try await webView.evaluateJavaScript("window.commitMessage") as? String
            XCTAssertEqual(message, expected)
        }
    }

    private func fixture(noRemote: Bool = false, registeredGitCommand: Bool? = nil,
                         restoredProject: Bool = false, pinnedSummary: Bool = false) async throws -> WKWebView {
        let webView = try await DashboardWebTestHarness.mountedWebView(html: """
        <!doctype html><html><body>
          <aside><nav><div class="sidebar-item"><button>New chat</button></div></nav></aside>
          <main>
            <div data-app-shell-header-toolbar><div>Chat title</div><div id="header-actions">
              <div data-control-group><button data-thread-summary-panel-toggle="true"
                aria-label="Summary" aria-pressed="\(pinnedSummary)">…</button></div>
            </div></div>
            <div id="composer"><textarea></textarea></div>
            <div hidden data-summary-panel-variant="summary">
              <div aria-haspopup="menu"><button id="other-git" data-slot="thread-summary-panel-item-trigger"></button></div>
            </div>
            <div hidden data-summary-panel-variant="summary">
              <div aria-haspopup="menu"><button id="current-git" data-slot="thread-summary-panel-item-trigger"></button></div>
            </div>
            <div hidden data-summary-panel-variant="summary"><button id="checkout-item" data-slot="thread-summary-panel-item-trigger">Branch unavailable</button></div>
          </main>
          <script>
            window.selected = 'current';
            window.noRemote = \(noRemote);
            window.electronBridge = { connectGitWorker() {} };
            window.gitClient = {
              async request({ method }) {
                await new Promise(resolve => setTimeout(resolve, 10));
                if (method === 'status-summary') {
                  return { type: 'success', stagedCount: 0, unstagedCount: window.uncommittedCount ?? 1, untrackedCount: window.untrackedCount ?? 0 };
                }
                if (method === 'branch-ahead-count') {
                  window.aheadChecks = (window.aheadChecks || 0) + 1;
                  return { commitsAhead: window.commitsAhead ?? 0 };
                }
                return { status: 'complete', remotes: window.noRemote ? [] : [{ name: 'origin' }], remotesOmitted: 0 };
              }
            };
            window.actions = [];
            window.allowCommit = true;
            window.delayMenu = 0;
            const branchActions = { props: { children: [
              { props: { branchState: undefined, commitBlockedReason: null, pushBlockedReason: null, onSwitchBranch() {} } }
            ] } };
            document.getElementById('composer').__reactFiber$test = {
              get memoizedProps() { return { conversationId: window.selected,
                ...(\(restoredProject) ? { selectedProject: null } : {}) }; }
            };
            function attachGit(id, threadID, path) {
              const row = document.getElementById(id);
              const trigger = row.parentElement;
              const menu = {
                triggerButton: { props: { children: {} } },
                children: branchActions,
                open: false,
                onOpenChange(open) {
                  menu.open = open;
                  document.getElementById('git-wrapper')?.remove();
                  trigger.removeAttribute('aria-controls');
                  if (!open) return;
                  setTimeout(() => {
                    if (!menu.open) return;
                    const wrapper = document.createElement('div');
                    wrapper.id = 'git-wrapper';
                    wrapper.setAttribute('data-radix-popper-content-wrapper', '');
                    const content = document.createElement('div');
                    content.id = 'git-menu'; content.setAttribute('role', 'menu');
                    for (const action of ['Commit', 'Push', 'Switch branch']) {
                      const item = document.createElement('button');
                      item.setAttribute('role', 'menuitem'); item.textContent = action;
                      item.setAttribute('aria-disabled', String((action === 'Push' && !window.allowPush)
                        || (action === 'Commit' && !window.allowCommit)));
                      item.addEventListener('click', () => {
                        window.menuOpacityAtSelection = getComputedStyle(wrapper).opacity;
                        window.actions.push([threadID, path, action]);
                        if (['Commit', 'Push'].includes(action) && window.showCommitDialog) {
                          const dialog = document.createElement('div'); dialog.setAttribute('role', 'dialog');
                          const wrapper = document.createElement('div'); wrapper.setAttribute('data-cmdk-root', '');
                          const root = document.createElement('div'); root.setAttribute('role', 'group');
                          const field = document.createElement('textarea');
                          field.value = window.draft ?? '';
                          field.__reactFiber$test = { memoizedProps: {
                            checked: true, onCheckedChange() {}, get value() { return field.value; },
                            onValueChange(value) { setTimeout(() => { field.value = value; }, 20); }
                          } };
                          dialog.append(field);
                          const menu = {};
                          root.setAttribute('data-codex-shortcut-capture', ''); root.tabIndex = -1;
                          for (const value of ['commit', 'commit-and-push', 'push']) {
                            const option = document.createElement('button');
                            option.setAttribute('cmdk-item', ''); option.id = value;
                            option.__reactFiber$test = { memoizedProps: { menu, value, onSelect() {} } };
                            option.setAttribute('data-selected', String(value === 'commit'));
                            option.setAttribute('aria-disabled', String(value === 'commit' && window.disableCommitConfirmation === true));
                            option.setAttribute('data-disabled', 'false');
                            option.addEventListener('click', () => {
                              window.commitMessage = field.value;
                              window.dialogOpacityAtSelection = getComputedStyle(dialog).opacity;
                              window.confirmed = true; window.confirmedAction = value; dialog.remove();
                            });
                            root.append(option);
                          }
                          dialog.__reactFiber$test = { memoizedProps: { open: true, enablePushActions: true,
                            onOpenChange() {}, conversationId: threadID, target: { root: path, hostConfig: { id: 'local' } } } };
                          wrapper.append(root); dialog.append(wrapper); document.body.append(dialog);
                        }
                      });
                      content.append(item);
                    }
                    wrapper.append(content); document.body.append(wrapper);
                    trigger.setAttribute('aria-controls', content.id);
                  }, window.delayMenu);
                }
              };
              row.__reactFiber$test = { memoizedProps: {}, return: { memoizedProps: menu, return: {
                memoizedProps: { surface: 'summary-panel', conversationId: threadID, registerCommands: true,
                  target: { hostId: 'local', root: path } }
              } } };
            }
            attachGit('other-git', 'other', '/tmp/other');
            attachGit('current-git', 'current', '/tmp/current');
            const deferGitQueries = \(registeredGitCommand.map { String($0) } ?? "null");
            if (deferGitQueries !== null) {
              const git = document.getElementById('current-git');
              const oldMenu = git.__reactFiber$test.return;
              const scope = oldMenu.return;
              scope.memoizedProps.deferQueries = deferGitQueries;
              const effect = {
                deps: [null, true, () => oldMenu.memoizedProps.onOpenChange(true), 'git.commit'],
                inst: { destroy() {} }
              };
              window.commitEffect = effect;
              effect.next = effect;
              const summary = {
                memoizedProps: { surface: 'summary-panel', deferGitQueries, registerCommands: true },
                child: { memoizedProps: { deferQueries: deferGitQueries }, child: { updateQueue: { lastEffect: effect } } }
              };
              const menuRow = { return: scope };
              scope.child = { child: { child: { ...summary, sibling: menuRow } } };
              document.getElementById('checkout-item').__reactFiber$test = { return: menuRow };
              git.remove();
              const observer = new MutationObserver(() => {
                // Reuse the native commit-dialog fixture without exposing a Git menu trigger.
                const item = document.querySelector('#git-menu [role=menuitem]');
                if (!item) return;
                item.click();
                oldMenu.memoizedProps.onOpenChange(false);
              });
              observer.observe(document.body, { childList: true, subtree: true });
            }
            window.setWorkflowRunning = (id, running) => {
              const trigger = document.getElementById(id);
              trigger.__reactFiber$test.return.memoizedProps.children = running ? { props: { children: [
                { props: { children: { props: { id: 'localConversation.gitActions.cancelWorkflow' } } } }
              ] } } : branchActions;
              trigger.replaceChildren(document.createElement(running ? 'span' : 'svg'));
            };
          </script>
        </body></html>
        """, mockGitClient: true)
        let payload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .uncommittedChangesAndUnpushedCommits),
        ])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(payload)).threads)")
        return webView
    }

    func testDeferredNativeGitCommandUsesTheMatchingDialogForAllThreeShortcuts() async throws {
        try await verifyRegisteredGitCommand(deferQueries: true)
    }

    func testLoadedSummaryWithoutGitMenuUsesTheMatchingDialogForAllThreeShortcuts() async throws {
        try await verifyRegisteredGitCommand(deferQueries: false)
    }

    private func verifyRegisteredGitCommand(deferQueries: Bool) async throws {
        let webView = try await fixture(registeredGitCommand: deferQueries)
        let compatibility = try await webView.evaluateJavaScript("window.__codexDashboard.readGitToolbar()") as? String
        XCTAssertEqual(compatibility, "compatible")
        _ = try await webView.evaluateJavaScript("window.showCommitDialog = true; window.commitsAhead = 1")
        for command in ["commit", "commit-and-push", "push"] {
            let button = #"document.querySelector('[data-git-action="\#(command)"]')"#
            try await DashboardWebTestHarness.waitForJavaScript("\(button)?.disabled === false", in: webView)
            _ = try await webView.evaluateJavaScript("\(button).click()")
            try await DashboardWebTestHarness.waitForJavaScript(
                "window.confirmedAction === '\(command)' && !document.body.hasAttribute('data-dashboard-git-handoff')",
                in: webView)
        }
    }

    func testPushCompletesWhenNativeMenuOpensItsDialog() async throws {
        let webView = try await fixture()
        _ = try await webView.evaluateJavaScript("window.allowPush = true; window.showCommitDialog = true")
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=push]').click()")
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'push' && !document.body.hasAttribute('data-dashboard-git-handoff')",
            in: webView)
    }

    func testHeaderActionsUseSelectedRepositoryWithSummaryHiddenAndRepairAfterReplacement() async throws {
        let webView = try await fixture()
        let labels = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('#header-actions .dashboard-git-toolbar button')].map(button => button.textContent)
        """) as? [String]
        XCTAssertEqual(labels, ["Commit", "Commit & push", "Push"])
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=commit]').click()")
        try await DashboardWebTestHarness.waitForJavaScript("window.actions.length === 1", in: webView)
        let action = try await webView.evaluateJavaScript("window.actions[0]") as? [String]
        XCTAssertEqual(action, ["current", "/tmp/current", "Commit"])
        _ = try await webView.evaluateJavaScript("""
        (() => {
          const old = document.getElementById('header-actions');
          const next = document.createElement('div'); next.id = 'header-actions';
          next.setAttribute('data-app-shell-header-slot-content', 'end');
          next.innerHTML = '<div data-control-group><button data-thread-summary-panel-toggle="true" aria-label="Summary">…</button></div>';
          const slot = document.createElement('div');
          slot.setAttribute('data-app-shell-header-slot', 'end');
          slot.append(next);
          old.closest('[data-app-shell-header-toolbar]').replaceWith(slot);
        })()
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelectorAll('#header-actions .dashboard-git-toolbar').length === 1", in: webView)
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.destroy()")
        try await Task.sleep(for: .milliseconds(80))
        let removed = try await webView.evaluateJavaScript("!document.querySelector('.dashboard-git-toolbar, [data-dashboard-git-menu]')") as? Bool
        XCTAssertEqual(removed, true)
    }

    func testDisabledPushNeverRunsAndMenuPlacementRestoresOnDestroy() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=push]').click()")
        try await DashboardWebTestHarness.waitForJavaScript("!!document.querySelector('[data-dashboard-git-menu]')", in: webView)
        try await Task.sleep(for: .milliseconds(100))
        let count = try await webView.evaluateJavaScript("window.actions.length") as? Int
        XCTAssertEqual(count, 0)
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.destroy()")
        try await Task.sleep(for: .milliseconds(80))
        let restored = try await webView.evaluateJavaScript("!document.querySelector('.dashboard-git-toolbar, [data-dashboard-git-menu], #git-menu')") as? Bool
        XCTAssertEqual(restored, true)
    }

    func testCommitStartsNativeWorkflowWithoutShowingEitherMenu() async throws {
        for noRemote in [false, true] {
            let webView = try await fixture(noRemote: noRemote)
            _ = try await webView.evaluateJavaScript("""
            window.showCommitDialog = true;
            document.querySelector('[data-git-action=commit]').click();
            """)
            try await DashboardWebTestHarness.waitForJavaScript(
                "window.confirmedAction === 'commit' && !document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
            let result = try await webView.evaluateJavaScript("""
            [window.actions.length === 1, window.menuOpacityAtSelection === '0',
              window.dialogOpacityAtSelection === '0', !document.querySelector('#git-menu, [role=dialog]')]
            """) as? [Bool]
            XCTAssertEqual(result, [true, true, true, true])
        }
    }

    func testDisabledCommitConfirmationIsNotActivatedAndNavigationCancelsHandoff() async throws {
        let webView = try await fixture()
        _ = try await webView.evaluateJavaScript("""
        window.showCommitDialog = true;
        window.disableCommitConfirmation = true;
        document.querySelector('[data-git-action=commit]').click();
        """)
        try await DashboardWebTestHarness.waitForJavaScript("!!document.querySelector('[role=dialog]')", in: webView)
        try await Task.sleep(for: .milliseconds(150))
        let blocked = try await webView.evaluateJavaScript("window.confirmed !== true") as? Bool
        XCTAssertEqual(blocked, true)
        _ = try await webView.evaluateJavaScript("""
        window.selected = 'other';
        document.querySelector('#commit').setAttribute('aria-disabled', 'false');
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "!document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
        let cancelled = try await webView.evaluateJavaScript("window.confirmed !== true") as? Bool
        XCTAssertEqual(cancelled, true)
    }

    func testCommitAndPushStartsCombinedWorkflowWithOneClick() async throws {
        let webView = try await fixture()
        _ = try await webView.evaluateJavaScript("""
        window.showCommitDialog = true;
        """)
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("""
        document.querySelector('[data-git-action=commit-and-push]').click();
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmed === true", in: webView)
        try await Task.sleep(for: .milliseconds(150))
        let started = try await webView.evaluateJavaScript("""
        [window.confirmedAction === 'commit-and-push', window.actions.length === 1,
          window.menuOpacityAtSelection === '0', window.dialogOpacityAtSelection === '0',
          !document.body.hasAttribute('data-dashboard-git-handoff')]
        """) as? [Bool]
        XCTAssertEqual(started, [true, true, true, true, true])
    }

    func testCommitOnlyEnablesPushDespiteStaleNativeNothingToPushHint() async throws {
        let webView = try await fixture()
        let dirtyPayload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .uncommittedChanges),
        ])
        _ = try await webView.evaluateJavaScript("""
        window.__codexDashboard.applyThreads((\(dirtyPayload)).threads);
        window.showCommitDialog = true;
        document.querySelector('[data-git-action=commit]').click();
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'commit' && !document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
        // The hidden native menu may retain its pre-commit no-commits hint.
        _ = try await webView.evaluateJavaScript("""
        (() => {
          const trigger = document.getElementById('current-git');
          trigger.__reactFiber$test.return.memoizedProps.children = { props: { children: [
            { props: { branchState: { branch: 'main' }, commitBlockedReason: null,
              pushBlockedReason: 'nothing-to-push', onSwitchBranch() {} } }
          ] } };
          trigger.replaceChildren(document.createElement('svg'));
        })()
        """)
        let committedPayload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .unpushedCommits),
        ])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(committedPayload)).threads)")
        let state = try await webView.evaluateJavaScript("""
        [...document.querySelectorAll('.dashboard-git-toolbar button')].map(button => button.disabled)
        """) as? [Bool]
        XCTAssertEqual(state, [true, true, false])
        // A later clean snapshot, after a push, disables Push again.
        let cleanPayload = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .clean),
        ])
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(cleanPayload)).threads)")
        let reason = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=push]').parentElement.title") as? String
        XCTAssertEqual(reason, "No unpushed commits.")
    }

    func testCombinedWorkflowKeepsPushDisabledUntilGitConfirmsCommitsRemain() async throws {
        let webView = try await fixture()
        let dirty = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .uncommittedChanges),
        ])
        let ahead = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .unpushedCommits),
        ])
        let clean = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: .clean),
        ])
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("""
        window.showCommitDialog = true;
        window.__codexDashboard.applyThreads((\(dirty)).threads);
        const push = document.querySelector('[data-git-action=push]');
        window.pushEnabled = false;
        new MutationObserver(() => { if (!push.disabled) window.pushEnabled = true; })
          .observe(push, { attributes: true, attributeFilter: ['disabled'] });
        document.querySelector('[data-git-action=commit-and-push]').click();
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'commit-and-push' && !document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(ahead)).threads)")
        try await DashboardWebTestHarness.waitForJavaScript("window.aheadChecks >= 2", in: webView)
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(clean)).threads)")
        let flashed = try await webView.evaluateJavaScript("window.pushEnabled") as? Bool
        XCTAssertEqual(flashed, false)

        // A later combined operation can leave an unpushed commit after failure.
        _ = try await webView.evaluateJavaScript("""
        window.confirmedAction = null;
        window.commitsAhead = 1;
        window.__codexDashboard.applyThreads((\(dirty)).threads);
        document.querySelector('[data-git-action=commit-and-push]').click();
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "window.confirmedAction === 'commit-and-push' && !document.body.hasAttribute('data-dashboard-git-handoff')", in: webView)
        _ = try await webView.evaluateJavaScript("window.__codexDashboard.applyThreads((\(ahead)).threads)")
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
    }

    func testPushStaysDisabledDuringNativeWorkflowAndRecoversWithoutSnapshot() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        // An operation in another mounted summary must not block this repository.
        _ = try await webView.evaluateJavaScript("window.setWorkflowRunning('other-git', true)")
        try await Task.sleep(for: .milliseconds(150))
        let available = try await webView.evaluateJavaScript("!document.querySelector('[data-git-action=push]').disabled") as? Bool
        XCTAssertEqual(available, true)

        // Native pushes can start outside our toolbar, with the summary hidden.
        _ = try await webView.evaluateJavaScript("window.setWorkflowRunning('current-git', true)")
        try await DashboardWebTestHarness.waitForJavaScript("document.querySelector('[data-git-action=push]').disabled", in: webView)
        let blocked = try await webView.evaluateJavaScript("""
        (() => {
          const buttons = [...document.querySelectorAll('.dashboard-git-toolbar button')];
          buttons.forEach(button => button.click());
          const push = buttons.find(button => button.dataset.gitAction === 'push');
          return buttons.every(button => button.disabled)
            && Number(getComputedStyle(push).opacity) === 0.4
            && push.parentElement.title.includes('Git operation') && window.actions.length === 0;
        })()
        """) as? Bool
        XCTAssertEqual(blocked, true)

        // Failure/cancellation may leave unpushed commits and no new snapshot.
        _ = try await webView.evaluateJavaScript("window.setWorkflowRunning('current-git', false)")
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        let restored = try await webView.evaluateJavaScript("document.querySelector('[data-git-action=push]').parentElement.title === 'Push'") as? Bool
        XCTAssertEqual(restored, true)
    }

    func testWorkflowUsesMountedReactTreeInsteadOfStaleFiber() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        _ = try await webView.evaluateJavaScript("""
        (() => {
          const trigger = document.getElementById('current-git');
          const old = trigger.__reactFiber$test;
          const menu = old.return;
          const scope = menu.return;
          const root = { stateNode: {} };
          scope.return = root;
          const nextRoot = { stateNode: root.stateNode };
          const nextScope = { memoizedProps: scope.memoizedProps, return: nextRoot };
          const nextMenu = { memoizedProps: { ...menu.memoizedProps, children: {
            props: { children: { props: { id: 'localConversation.gitActions.cancelWorkflow' } } }
          } }, return: nextScope };
          const next = { memoizedProps: old.memoizedProps, return: nextMenu };
          for (const [a, b] of [[old, next], [menu, nextMenu], [scope, nextScope], [root, nextRoot]]) {
            a.alternate = b; b.alternate = a;
          }
          root.child = scope; scope.child = menu; menu.child = old;
          nextRoot.child = nextScope; nextScope.child = nextMenu; nextMenu.child = next;
          root.stateNode.current = nextRoot;
          window.finishWorkflow = () => {
            root.stateNode.current = root;
            trigger.replaceChildren(document.createElement('svg'));
          };
          trigger.replaceChildren(document.createElement('span'));
        })()
        """)
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelector('[data-git-action=push]').parentElement.title.includes('Git operation')", in: webView)
        _ = try await webView.evaluateJavaScript("window.finishWorkflow()")
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
    }

    func testNoRemoteDisablesBothPushShortcutsAndNativeMenuPush() async throws {
        let webView = try await fixture(noRemote: true)
        try await DashboardWebTestHarness.waitForJavaScript(
            "document.querySelector('[data-git-action=push]').parentElement.title.includes('No Git remote')", in: webView)
        let disabled = try await webView.evaluateJavaScript("""
        [document.querySelector('[data-git-action=push]').disabled,
          document.querySelector('[data-git-action=commit-and-push]').disabled,
          !document.querySelector('[data-git-action=commit]').disabled]
        """) as? [Bool]
        XCTAssertEqual(disabled, [true, true, true])
        _ = try await webView.evaluateJavaScript("window.allowCommit = false; document.querySelector('[data-git-action=commit]').click()")
        try await DashboardWebTestHarness.waitForJavaScript("!!document.querySelector('[data-dashboard-git-menu]')", in: webView)
        let blocked = try await webView.evaluateJavaScript("""
        (() => {
          const push = [...document.querySelectorAll('#git-menu [role=menuitem]')].find(item => item.textContent === 'Push');
          push.click();
          return push.getAttribute('aria-disabled') === 'true' && window.actions.length === 0;
        })()
        """) as? Bool
        XCTAssertEqual(blocked, true)
    }

    func testButtonsFollowRepositoryChangesAndUnpushedCommitsAcrossSnapshots() async throws {
        let webView = try await fixture()
        try await DashboardWebTestHarness.waitForJavaScript("!document.querySelector('[data-git-action=push]').disabled", in: webView)
        let cases: [(ProjectGitStatus, [Bool])] = [
            (.clean, [true, true, true]),
            (.unavailable, [true, true, true]),
            (.uncommittedChanges, [false, false, true]),
            (.unpushedCommits, [true, true, false]),
            (.uncommittedChangesAndUnpushedCommits, [false, false, false]),
            (.clean, [true, true, true]),
        ]
        for (status, expected) in cases {
            let payload = try DashboardWebTestHarness.snapshotPayload(for: [
                .fixture(id: "current", checkoutPath: "/tmp/current", projectGitStatus: status),
            ])
            let actual = try await webView.evaluateJavaScript("""
            (() => {
              window.__codexDashboard.applyThreads((\(payload)).threads);
              return [...document.querySelectorAll('.dashboard-git-toolbar button')].map(button => button.disabled);
            })()
            """) as? [Bool]
            XCTAssertEqual(actual, expected, "Unexpected availability for \(status)")
        }
        _ = try await webView.evaluateJavaScript("""
        document.querySelector('[data-git-action=commit]').click();
        document.querySelector('[data-git-action=push]').click();
        document.querySelector('[data-git-action=commit-and-push]').click();
        """)
        let activations = try await webView.evaluateJavaScript("window.actions.length") as? Int
        XCTAssertEqual(activations, 0)
    }

    func testNavigationCancelsDelayedCommitInsteadOfActingOnAnotherChat() async throws {
        let webView = try await fixture()
        _ = try await webView.evaluateJavaScript("""
        window.delayMenu = 200;
        document.querySelector('[data-git-action=commit]').click();
        window.selected = 'other';
        document.querySelector('textarea').setAttribute('aria-expanded', 'false');
        """)
        try await Task.sleep(for: .milliseconds(350))
        let count = try await webView.evaluateJavaScript("window.actions.length") as? Int
        XCTAssertEqual(count, 0)
    }
}
