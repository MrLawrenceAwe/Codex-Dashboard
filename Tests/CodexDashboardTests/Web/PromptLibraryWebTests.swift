import WebKit
import XCTest

@testable import CodexDashboard

@MainActor
final class PromptLibraryWebTests: SerializedDashboardWebTestCase {
    func testPromptInsertionCancelsWhenDestinationChangesDuringAsyncWork() async throws {
        for operation in ["clipboard", "preset"] {
            for destination in ["chat", "project", "editor", "unmount", "reopen", "unchanged"] {
                let webView = try await DashboardWebTestHarness.promptLibraryWebView()
                _ = try await webView.evaluateJavaScript("window.__codexDashboard.destroy()")
                let injection = try InjectionBundle.load()
                let exposedPicker = try DashboardWebTestHarness.instrumentSource(
                    injection.mountExpression, anchor: "return { applyPreset };",
                    replacement: "return window.__promptPickerForTests = { applyPreset };")
                let trackedInsertion = try DashboardWebTestHarness.instrumentSource(
                    exposedPicker, anchor: "void insertSavedPrompt(prompt).then((inserted) => {",
                    replacement: "void (window.__promptInsertionForTests = insertSavedPrompt(prompt)).then((inserted) => {")
                _ = try await webView.evaluateJavaScript(trackedInsertion)
                let result = try await webView.evaluateAsyncJavaScript("""
                (async () => {
                  const shell = document.querySelector('.composer-shell');
                  const props = { conversationId: \(destination == "project" || destination == "editor" ? "null" : "'chat-a'"),
                    selectedProject: { type: 'local', projectId: \(destination == "editor" ? "null" : "'project-a'") } };
                  shell.__reactFiber$promptDestination = { memoizedProps: props, return: null };
                  let release;
                  const gate = new Promise(resolve => { release = resolve; });
                  let applied = false;
                  if ('\(operation)' === 'clipboard') {
                    Object.defineProperty(navigator, 'clipboard', { configurable: true,
                      value: { readText: async () => { await gate; return 'Clipboard text'; } } });
                  } else {
                    window.__promptPickerForTests.applyPreset = async (preset, options) => {
                      await gate;
                      if (options && !options.isCurrent()) return false;
                      applied = true;
                      return true;
                    };
                  }
                  window.__codexDashboard.applyPromptLibrary({
                    version: \(PromptLibrarySchema.currentVersion), sections: ['General'],
                    prompts: [{ id: 'prompt', name: 'Prompt', scope: { type: 'global' },
                      content: '\(operation == "clipboard" ? "Prompt {{clipboard}}" : "Prompt content")',
                      \(operation == "preset" ? "preset: { reasoningEffort: 'low' }, usePreset: true," : "")
                    }],
                  });
                  document.querySelector('[data-codex-prompt-library-button]').click();
                  document.querySelector('[data-prompt-use]').click();
                  if ('\(destination)' === 'chat') props.conversationId = 'chat-b';
                  if ('\(destination)' === 'project') props.selectedProject.projectId = 'project-b';
                  if ('\(destination)' === 'editor') {
                    const editor = document.querySelector('textarea');
                    editor.replaceWith(editor.cloneNode());
                  }
                  if ('\(destination)' === 'unmount') window.__codexDashboard.destroy();
                  if ('\(destination)' === 'reopen') document.querySelector('[data-codex-prompt-library-button]').click();
                  release();
                  const inserted = await window.__promptInsertionForTests;
                  return [inserted, document.querySelector('textarea').value, applied,
                    !!document.getElementById('codex-dashboard-prompt-library-dialog')];
                })()
                """) as? [AnyHashable]
                let unchanged = destination == "unchanged"
                let content = operation == "clipboard" ? "Prompt Clipboard text" : "Prompt content"
                XCTAssertEqual(result, [unchanged, unchanged ? content : "",
                                        unchanged && operation == "preset", destination == "reopen"],
                               "\(operation), \(destination)")
            }
        }
    }

    func testSavingPromptDraftPreservesConcurrentChangesToUntouchedFields() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const api = window.__codexDashboard;
          const library = { version: \(PromptLibrarySchema.currentVersion), sections: ['Original section'],
            prompts: [{ id: 'prompt', name: 'Original name', content: 'Original body',
              section: 'Original section', scope: { type: 'global' },
              preset: { reasoningEffort: 'medium' }, usePreset: true }] };
          api.applyPromptLibrary(library);
          document.querySelector('[data-codex-prompt-library-button]').click();
          document.querySelector('[data-prompt-edit]').click();
          document.querySelector('[name="name"]').value = 'Local name';
          api.applyPromptLibrary({ ...library, sections: ['Remote section'], prompts: [{
            ...library.prompts[0], content: 'Remote body', section: 'Remote section',
            scope: { type: 'project', projectPath: '/remote/project' },
            preset: { reasoningEffort: 'high' }, usePreset: false,
          }] });
          document.querySelector('[data-prompt-form]').requestSubmit();
          const pending = JSON.parse(api.exportPendingPromptLibrary());
          const saved = pending.prompts[0];
          return [saved.name, saved.content, saved.section, saved.scope.projectPath,
            saved.preset.reasoningEffort, !!saved.usePreset, pending.sections.includes('Original section')];
        })()
        """) as? [AnyHashable]
        XCTAssertEqual(result, ["Local name", "Remote body", "Remote section", "/remote/project", "high", false, false])
    }

    func testPromptDraftChangesAndPresetRemovalPreserveRemoteEditsAndDeletion() async throws {
        for deleted in [false, true] {
            let webView = try await DashboardWebTestHarness.promptLibraryWebView()
            let result = try await webView.evaluateJavaScript("""
            (() => {
              const api = window.__codexDashboard;
              const library = { version: \(PromptLibrarySchema.currentVersion), sections: ['Original section'],
                prompts: [{ id: 'prompt', name: 'Original name', content: 'Original body',
                  section: 'Original section', scope: { type: 'global' },
                  preset: { reasoningEffort: 'medium' }, usePreset: true }] };
              api.applyPromptLibrary(library);
              document.querySelector('[data-codex-prompt-library-button]').click();
              document.querySelector('[data-prompt-edit]').click();
              document.querySelector('[name="content"]').value = 'Local body';
              document.querySelector('[name="hasPreset"]').click();
              api.applyPromptLibrary({ ...library, sections: ['Remote section'], prompts: \(deleted ? "[]" : "[{ ...library.prompts[0], name: 'Remote name', section: 'Remote section' }]") });
              document.querySelector('[data-prompt-form]').requestSubmit();
              const pending = JSON.parse(api.exportPendingPromptLibrary());
              if (\(deleted)) return [pending.prompts.length, pending.sections.includes('Original section')];
              const saved = pending.prompts[0];
              return [saved.name, saved.content, saved.section, !!saved.preset, !!saved.usePreset,
                pending.sections.includes('Original section')];
            })()
            """) as? [AnyHashable]
            XCTAssertEqual(result, deleted ? [0, false]
                           : ["Remote name", "Local body", "Remote section", false, false, false])
        }
    }

    func testLegacyCachedAndPendingPresetsMigrateWithoutLosingEdits() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        _ = try await webView.evaluateJavaScript("""
        (() => {
          window.__codexDashboard.destroy();
          const prompt = {id:'saved',name:'Saved',content:'Original',scope:{type:'global'},
            preset:{model:'gpt-future',reasoningEffort:'light',speed:'fast'},usePreset:true};
          const base = {version:3,prompts:[prompt],sections:['General']};
          localStorage.setItem('codex-dashboard.prompt-library', JSON.stringify(base));
          localStorage.setItem('codex-dashboard.pending-prompt-change.0000000000001.legacy',
            JSON.stringify({base,desired:{...base,prompts:[{...prompt,content:'Unsaved edit'}]}}));
        })()
        """)
        _ = try await webView.evaluateJavaScript(try InjectionBundle.load().mountExpression)
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const api = window.__codexDashboard;
          const pending = JSON.parse(api.exportPendingPromptLibrary());
          api.acknowledgePendingPromptLibrary(pending);
          return [pending.version,pending.prompts.length,pending.prompts[0].content,
            pending.prompts[0].preset.model,pending.prompts[0].preset.reasoningEffort,
            pending.prompts[0].usePreset,api.exportPendingPromptLibrary() === null];
        })()
        """) as? [AnyHashable]
        XCTAssertEqual(result, [PromptLibrarySchema.currentVersion, 1, "Unsaved edit", "gpt-future", "low", true, true])
    }

    func testStalePromptEditPreservesConcurrentPromptAndSectionDeletions() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const prompt = (id, section, content = 'Original') => ({
            id, name: id, content, section, scope: { type: 'global' },
          });
          const base = { version: \(PromptLibrarySchema.currentVersion),
            prompts: [prompt('deleted', 'Personal'), prompt('survivor', 'Work')],
            sections: ['Personal', 'Work', 'Empty section'] };
          window.__codexDashboard.applyPromptLibrary(base);
          const remote = { ...base, prompts: [prompt('survivor', 'Work', 'Remote notes')],
            sections: ['Work'] };
          const desired = { ...base,
            prompts: [prompt('deleted', 'Personal', 'Stale edit'),
              prompt('survivor', 'Work'), prompt('added', 'New section')],
            sections: [...base.sections, 'New section'] };
          localStorage.setItem('codex-dashboard.pending-prompt-change.0000000000001.remote',
            JSON.stringify({ base, desired: remote }));
          localStorage.setItem('codex-dashboard.pending-prompt-change.0000000000002.local',
            JSON.stringify({ base, desired }));
          const merged = JSON.parse(window.__codexDashboard.exportPendingPromptLibrary());
          return [!merged.prompts.some(item => item.id === 'deleted'),
            merged.prompts.some(item => item.id === 'added'),
            merged.prompts.find(item => item.id === 'survivor').content,
            !merged.sections.includes('Personal'), !merged.sections.includes('Empty section'),
            merged.sections.includes('New section'), merged.prompts.length];
        })()
        """) as? [AnyHashable]
        XCTAssertEqual(result, [true, true, "Remote notes", true, true, true, 2])
    }

    func testNewPromptInConcurrentlyDeletedSectionMovesToGeneralInEitherSaveOrder() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const base = { version: \(PromptLibrarySchema.currentVersion), prompts: [], sections: ['Personal'] };
          window.__codexDashboard.applyPromptLibrary(base);
          const desired = { ...base, prompts: [{ id: 'added', name: 'New prompt',
            content: 'Keep this content', section: 'Personal', scope: { type: 'global' } }] };
          const deletion = { ...base, sections: [] };
          return [[deletion, desired], [desired, deletion]].map(changes => {
            changes.forEach((change, index) => {
              localStorage.setItem('codex-dashboard.pending-prompt-change.' + index,
                JSON.stringify({ base, desired: change }));
            });
            const merged = JSON.parse(window.__codexDashboard.exportPendingPromptLibrary());
            return [merged.prompts.length, merged.prompts[0].content,
              merged.prompts[0].section, !merged.sections.includes('Personal')];
          });
        })()
        """) as? [[AnyHashable]]
        let expected: [AnyHashable] = [1, "Keep this content", "General", true]
        XCTAssertEqual(result, [expected, expected])
    }

    func testStalePromptAddOrDeletePreservesConcurrentReorderInEitherSaveOrder() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const api = window.__codexDashboard;
          const prompt = id => ({ id, name: id, content: id, section: 'General', scope: { type: 'global' } });
          const [a, b, c, d] = ['A', 'B', 'C', 'D'].map(prompt);
          const base = { version: \(PromptLibrarySchema.currentVersion), prompts: [a, b, c], sections: ['General'] };
          api.applyPromptLibrary(base);
          document.querySelector('[data-codex-prompt-library-button]').click();
          document.querySelector('[data-prompt-move-up="B"]').click();
          const reorder = JSON.parse(api.exportPendingPromptLibrary());
          const addition = { ...base, prompts: [a, b, c, d] };
          const deletion = { ...base, prompts: [a, b] };
          return [[reorder, addition], [addition, reorder], [reorder, deletion], [deletion, reorder]].map(changes => {
            api.discardPendingPromptLibrary();
            changes.forEach((desired, index) => {
              localStorage.setItem('codex-dashboard.pending-prompt-change.' + index, JSON.stringify({ base, desired }));
            });
            return JSON.parse(api.exportPendingPromptLibrary()).prompts.map(item => item.id).join('');
          });
        })()
        """) as? [String]
        XCTAssertEqual(result, ["BACD", "BACD", "BA", "BA"])
    }

    func testConcurrentPromptReordersInDifferentSectionsBothPersist() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let injection = try InjectionBundle.load()
        let result = try await webView.callAsyncJavaScript("""
            const prompt = (id, section) => ({ id, name: id, content: id, section, scope: { type: 'global' } });
            const base = { version: \(PromptLibrarySchema.currentVersion), sections: ['One', 'Two'],
              prompts: [prompt('A', 'One'), prompt('B', 'One'), prompt('C', 'Two'), prompt('D', 'Two')] };
            const api = window.__codexDashboard;
            const host = '<aside role="navigation"><button class="sidebar-item">New chat</button></aside>'
              + '<main><div class="composer-shell"><textarea placeholder="Do anything"></textarea>'
              + '<div class="composer-toolbar"><button aria-label="Add">+</button></div></div></main>';
            return [['B', 'D'], ['D', 'B']].map(moves => {
              api.discardPendingPromptLibrary();
              api.applyPromptLibrary(base);
              const frames = moves.map(() => {
                const frame = document.createElement('iframe');
                document.body.append(frame);
                const child = frame.contentWindow;
                child.document.body.innerHTML = host;
                child.eval(injection);
                child.document.querySelector('[data-codex-prompt-library-button]').click();
                return frame;
              });
              try {
                // Both frames act before the queued storage events can refresh them.
                const now = Date.now();
                frames.forEach((frame, index) => {
                  const child = frame.contentWindow;
                  child.Date.now = () => now + index;
                  child.document.querySelector(`[data-prompt-move-up="${moves[index]}"]`).click();
                });
                const merged = JSON.parse(api.exportPendingPromptLibrary());
                api.acknowledgePendingPromptLibrary(merged);
                api.applyPromptLibrary(merged);
                frames.forEach(frame => frame.contentWindow.__codexDashboard.applyPromptLibrary(merged));
                const order = frame => [...frame.contentDocument.querySelectorAll('[data-prompt-row-id]')]
                  .map(row => row.dataset.promptRowId).join('');
                return [merged.prompts.map(item => item.id).join(''), ...frames.map(order)];
              } finally {
                frames.forEach(frame => frame.remove());
              }
            });
            """, arguments: ["injection": injection.mountExpression], in: nil, contentWorld: .page) as? [[String]]
        let expected = ["BADC", "BADC", "BADC"]
        XCTAssertEqual(result, [expected, expected])
    }

    func testProjectPromptKeepsTrailingSpaceInFolderScope() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let snapshot = try DashboardWebTestHarness.snapshotPayload(for: [
            .fixture(id: "space-chat", title: "Folder chat", checkoutPath: "/tmp/Project "),
        ])
        let result = try await webView.evaluateJavaScript("""
        (() => {
          const api = window.__codexDashboard;
          for (const [projectId, path] of [['plain', '/tmp/Project'], ['space', '/tmp/Project ']]) {
            const row = document.createElement('div');
            row.dataset.appActionSidebarProjectId = projectId;
            row.__reactFiber$test = { memoizedProps: {}, return: { memoizedProps: { group: {
              projectId, projectKind: 'local', label: projectId, path,
            } }, return: null } };
            document.querySelector('aside').append(row);
          }
          const selectedProject = { projectId: 'space', type: 'local' };
          const composer = document.querySelector('.composer-shell');
          composer.__reactFiber$test = { memoizedProps: { selectedProject } };
          const open = () => document.querySelector('[data-codex-prompt-library-button]').click();
          const close = () => document.querySelector('button[data-prompt-close]').click();
          const visible = () => Boolean(document.querySelector('[data-prompt-use]'));
          open();
          document.querySelector('[data-prompt-new]').click();
          document.querySelector('[name="name"]').value = 'Scoped prompt';
          document.querySelector('[name="content"]').value = 'Project-specific content';
          document.querySelector('[data-prompt-form]').requestSubmit();
          const pending = JSON.parse(api.exportPendingPromptLibrary());
          api.acknowledgePendingPromptLibrary(pending);
          api.applyPromptLibrary(pending);
          close();
          selectedProject.projectId = 'plain';
          open();
          const visibleInPlainProject = visible();
          close();
          selectedProject.projectId = 'space';
          open();
          const visibleInSpacedProject = visible();
          close();
          api.applyThreads((\(snapshot)).threads);
          composer.__reactFiber$test.memoizedProps = { conversationId: 'space-chat' };
          open();
          return [pending.prompts[0].scope.projectPath, visibleInPlainProject, visibleInSpacedProject, visible()];
        })()
        """) as? [AnyHashable]
        XCTAssertEqual(result, ["/tmp/Project ", false, true, true])
    }

    func testRendererPromptValidationMatchesNativeRequiredFields() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript(
            """
            JSON.stringify([
              window.__codexDashboard.applyPromptLibrary({
                version: \(PromptLibrarySchema.currentVersion),
                prompts: [{ id: '', name: 'Name', content: 'Content', scope: { type: 'global' } }],
                sections: [],
              }),
              window.__codexDashboard.applyPromptLibrary({
                version: \(PromptLibrarySchema.currentVersion),
                prompts: [{ id: 'id', name: '', content: 'Content', scope: { type: 'global' } }],
                sections: [],
              }),
              window.__codexDashboard.applyPromptLibrary({
                version: \(PromptLibrarySchema.currentVersion),
                prompts: [{ id: 'id', name: 'Name', content: '', scope: { type: 'global' } }],
                sections: [],
              }),
              window.__codexDashboard.applyPromptLibrary({
                version: \(PromptLibrarySchema.currentVersion),
                prompts: [{ id: 'id', name: 'Name', content: 'Content', scope: { type: 'global' } }],
                sections: [],
              }),
            ])
            """
        ) as? String

        XCTAssertEqual(result, "[false,false,false,true]")
    }

    func testProjectPromptCanBeCreatedFromProjectNewChatBeforeThreadExists() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              const projectID = 'project-a-id';
              const projectRow = document.createElement('div');
              projectRow.dataset.appActionSidebarProjectId = projectID;
              projectRow.__reactFiber$test = {
                memoizedProps: {},
                return: {
                  memoizedProps: {
                    group: {
                      projectId: projectID,
                      projectKind: 'local',
                      label: 'Project A',
                      path: '/tmp/project-a',
                    },
                  },
                  return: null,
                },
              };
              document.querySelector('aside').append(projectRow);

              const composerShell = document.querySelector('.composer-shell');
              composerShell.__reactFiber$test = {
                memoizedProps: {
                  selectedProject: { projectId: projectID, type: 'local' },
                },
                return: null,
              };

              document.querySelector('[data-codex-prompt-library-button]').click();
              document.querySelector('[data-prompt-new]').click();
              const scopeOptions = [...document.querySelector('[name="scope"]').options]
                .map((option) => option.textContent);
              document.querySelector('[name="name"]').value = 'New chat project prompt';
              document.querySelector('[name="content"]').value = 'Project-only content';
              document.querySelector('[data-prompt-form] button[type="submit"]').click();
              const stored = JSON.parse(window.__codexDashboard.exportPromptLibrary());
              return {
                headings: [...document.querySelectorAll('.dashboard-prompt-scope > h3')]
                  .map((heading) => heading.textContent),
                scopeOptions,
                scope: stored.prompts[0].scope,
              };
            })()
            """
        ) as? [String: Any]
        let values = try XCTUnwrap(result)

        XCTAssertEqual(values["headings"] as? [String], ["This project · Project A", "All projects"])
        XCTAssertEqual(values["scopeOptions"] as? [String], ["All projects", "This project · Project A"])
        XCTAssertEqual(
            values["scope"] as? [String: String],
            ["type": "project", "projectPath": "/tmp/project-a"]
        )
    }

    func decodeJSONObject(_ json: String) throws -> [String: Any] {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        return try XCTUnwrap(object as? [String: Any])
    }

    func testPromptDialogKeyboardBehaviorAndInMemorySave() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()

        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              const launcher = document.querySelector('[data-codex-prompt-library-button]');
              launcher.focus();
              launcher.click();
              const lastButton = document.querySelector('[data-prompt-new-section]');
              lastButton.focus();
              lastButton.dispatchEvent(new KeyboardEvent('keydown', {
                key: 'Tab', bubbles: true, cancelable: true,
              }));
              const tabWrapped = document.activeElement.matches('[data-prompt-close]');

              document.querySelector('textarea[placeholder="Do anything"]').focus();
              document.activeElement.dispatchEvent(new KeyboardEvent('keydown', {
                key: 'Escape', bubbles: true, cancelable: true,
              }));
              const escapeClosedFromOutside = !document.getElementById('codex-dashboard-prompt-library-dialog');

              launcher.click();
              document.querySelector('[data-prompt-new]').click();
              document.querySelector('[name="name"]').value = 'Unsaved prompt';
              document.querySelector('[name="content"]').value = 'This must not appear as saved.';
              document.querySelector('[data-prompt-form] button[type="submit"]').click();
              return [
                tabWrapped,
                escapeClosedFromOutside,
                !document.querySelector('[data-prompt-form]'),
                document.querySelector('[data-prompt-storage-error]').hidden,
                Boolean(document.querySelector('[data-prompt-use]')),
              ];
            })()
            """
        ) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Bool, true)
        XCTAssertEqual(values[1] as? Bool, true)
        XCTAssertEqual(values[2] as? Bool, true)
        XCTAssertEqual(values[3] as? Bool, true)
        XCTAssertEqual(values[4] as? Bool, true)
    }

    func testPromptStoreIgnoresObsoleteStorageKeys() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        _ = try await webView.evaluateJavaScript(
            """
            (() => {
              window.__codexDashboard.destroy();
              localStorage.removeItem('codex-dashboard.prompt-library');
              localStorage.setItem('codex-dashboard.saved-prompts', JSON.stringify([{
                id: 'obsolete-prompt', name: 'Obsolete prompt', content: 'Ignore me', section: 'Old',
              }]));
              localStorage.setItem('codex-dashboard.prompt-sections', JSON.stringify(['Old']));
            })()
            """
        )

        let injection = try InjectionBundle.load()
        _ = try await webView.evaluateJavaScript(injection.mountExpression)
        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              document.querySelector('[data-codex-prompt-library-button]').click();
              return [
                document.querySelectorAll('[data-prompt-use]').length,
                Boolean(document.querySelector('[data-prompt-section="Old"]')),
                localStorage.getItem('codex-dashboard.prompt-library'),
              ];
            })()
            """
        ) as? [Any]
        let values = try XCTUnwrap(result)
        XCTAssertEqual(values[0] as? Int, 0)
        XCTAssertEqual(values[1] as? Bool, false)
        XCTAssertNil(values[2] as? String)
    }

    func testSelectionPlaceholderUsesTextareaSelectionCapturedBeforeDialogOpens() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              const composer = document.querySelector('textarea[placeholder="Do anything"]');
              composer.value = 'alpha beta gamma';
              composer.focus();
              composer.setSelectionRange(6, 10);
              document.querySelector('[data-codex-prompt-library-button]').click();
              document.querySelector('[data-prompt-new]').click();
              document.querySelector('[name="name"]').value = 'Use selection';
              document.querySelector('[name="content"]').value = 'Selected: {{selection}}';
              document.querySelector('[data-prompt-form] button[type="submit"]').click();
              document.querySelector('[data-prompt-use]').click();
              return composer.value;
            })()
            """
        ) as? String

        XCTAssertEqual(result, "alpha Selected: beta gamma")
    }

    func testPlaceholderExpansionPreservesTokensInsideSelectedAndClipboardText() async throws {
        for includesClipboard in [false, true] {
            let webView = try await DashboardWebTestHarness.promptLibraryWebView()
            let result = try await webView.evaluateAsyncJavaScript(
                """
                (async () => {
                  const composer = document.querySelector('textarea[placeholder="Do anything"]');
                  composer.value = 'Literal {{clipboard}} and {{selection}} $&';
                  composer.focus();
                  composer.setSelectionRange(0, composer.value.length);
                  Object.defineProperty(navigator, 'clipboard', { configurable: true,
                    value: { readText: async () => 'Clipboard {{selection}} {{clipboard}} $&' } });
                  document.querySelector('[data-codex-prompt-library-button]').click();
                  document.querySelector('[data-prompt-new]').click();
                  document.querySelector('[name="name"]').value = 'Literal placeholders';
                  document.querySelector('[name="content"]').value =
                    'Selected: {{selection}}\(includesClipboard ? " | Copied: {{clipboard}}" : "")';
                  document.querySelector('[data-prompt-form] button[type="submit"]').click();
                  document.querySelector('[data-prompt-use]').click();
                  for (let attempt = 0; attempt < 50; attempt += 1) {
                    if (!document.querySelector('[data-prompt-use]')) break;
                    await new Promise((resolve) => setTimeout(resolve, 10));
                  }
                  return composer.value;
                })()
                """
            ) as? String

            XCTAssertEqual(result, "Selected: Literal {{clipboard}} and {{selection}} $&"
                + (includesClipboard ? " | Copied: Clipboard {{selection}} {{clipboard}} $&" : ""))
        }
    }

    func testLibraryRefreshDoesNotReplaceAnActivePromptEdit() async throws {
        let webView = try await DashboardWebTestHarness.promptLibraryWebView()
        let result = try await webView.evaluateJavaScript(
            """
            (() => {
              const library = {
                version: \(PromptLibrarySchema.currentVersion),
                prompts: [{
                  id: 'prompt-1',
                  name: 'Original name',
                  content: 'Original content',
                  scope: { type: 'global' },
                }],
                sections: [],
              };
              window.__codexDashboard.applyPromptLibrary(library);
              document.querySelector('[data-codex-prompt-library-button]').click();
              document.querySelector('[data-prompt-edit="prompt-1"]').click();

              const name = document.querySelector('[name="name"]');
              const content = document.querySelector('[name="content"]');
              name.value = 'Draft name';
              content.value = 'Draft content being edited';
              content.focus();
              content.setSelectionRange(6, 13);

              window.__codexDashboard.applyPromptLibrary({
                ...library,
                sections: ['New external section'],
              });

              return {
                sameNameElement: name === document.querySelector('[name="name"]'),
                sameContentElement: content === document.querySelector('[name="content"]'),
                name: name.value,
                content: content.value,
                selection: [content.selectionStart, content.selectionEnd],
                contentFocused: document.activeElement === content,
              };
            })()
            """
        ) as? [String: Any]
        let values = try XCTUnwrap(result)

        XCTAssertEqual(values["sameNameElement"] as? Bool, true)
        XCTAssertEqual(values["sameContentElement"] as? Bool, true)
        XCTAssertEqual(values["name"] as? String, "Draft name")
        XCTAssertEqual(values["content"] as? String, "Draft content being edited")
        XCTAssertEqual(values["selection"] as? [Int], [6, 13])
        XCTAssertEqual(values["contentFocused"] as? Bool, true)
    }

}
