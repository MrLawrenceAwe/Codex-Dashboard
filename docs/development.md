# Development and testing

## Build toolchain

GitHub Actions selects Xcode 26.6 explicitly on macOS 26 and runs the test suite
followed by a release build. The WebKit tests require Safari 26.4 or newer's
CSS zoom coordinate behavior; older WebKit versions report unscaled rectangles.
Use Xcode 26.6 for development; the application's deployment target remains macOS 14.

## Local signing

`install.sh` resolves its signing certificate through `Packaging/signing-identity.sh`.
The first local install creates a dedicated self-signed certificate in the login
Keychain, trusted for code signing. Later installs reuse that certificate; they do
not fall back to ad-hoc signing. Set `SIGNING_IDENTITY` to use an existing certificate.
When the login keychain password is unavailable, run
`python3 Packaging/signing-keychain.py --create` once. This creates an isolated
`codex-dashboard-build.keychain-db` with a generated password kept under
`~/Library/Application Support/Codex Dashboard/build-signing/` with private file
permissions. Later installs unlock and reuse it automatically. The password is
passed to `security` on stdin and never included in process arguments or build logs.
Only Apple signing tools are authorized to use its non-extractable signing key.
The user's default keychain is retained. The signing keychain is added to the
search list only for each signing command; the previous list is restored afterward.

Set `SIGNING_KEYCHAIN` to select another build-signing keychain. It must already
be unlocked; the installer searches and signs explicitly with that keychain.
This supports builds when the login keychain password is unavailable, without
resetting the login keychain. A new signing certificate can require saved-account
access to be approved again; existing credentials remain in their original keychain.
An invalid existing local identity fails installation so an unexpected certificate
replacement cannot silently change the app’s designated signing requirement. The certificate
and non-extractable private key stay in Keychain; temporary key files are removed.
This is a local development identity, not a Developer ID distribution identity.
Its stable designated requirement does not imply a stable Keychain partition:
macOS uses `cdhash:` for self-signed apps and an Apple-verified `teamid:` for
Apple development/Developer ID apps. Changed resources alter the code hash, so
self-signed rebuilds can still prompt. An unchanged rebuild is not a valid test
of approval persistence across code or resource changes.

`DashboardKeychainProtocol` defines shared Codable request/response messages and typed operations.
`CodexDashboardKeychainHelper` owns all saved-account Keychain operations. Its
native vault lives in the independent `DashboardKeychain` target so dashboard code
and resource changes do not change its executable. The installer signs the helper
individually, then signs the containing app without recursively re-signing it.
The helper checks the calling process's Dashboard identifier and certificate against
its own certificate before accepting a single JSON request on stdin. Credential
bytes travel over pipes, never argv or environment variables. Background calls
retain their no-interaction policy: the single-request helper disables traditional
Keychain Services UI, and queries fail instead of prompting or skipping protected
items. Existing Keychain items and their UUIDs stay
in place; previous protected items retain their recovery path to avoid data loss.
Helper or toolchain changes can change its code hash and require reauthorization.

After `swift build -c release`, run `python3 Packaging/verify-keychain-helper.py`
to exercise a disposable item under a fixed probe service. The test changes the
calling app's resources, verifies its code hash changed while the helper's did not,
then reads and writes without interaction. It also rejects an unsigned caller
and removes its disposable item. It never accesses saved-account credentials.

## Preview

Run `./DashboardPreview/generate.sh`, then open `DashboardPreview/index.html` in a
browser. Regenerate after changing renderer resources or the prompt schema. The
ignored `injection.js` is built by the production `InjectionBundle` loader, including
the Swift-defined prompt schema; preview fixtures use the current thread contract.
Generation exits before starting the menu-bar application.

## Code organisation

Swift source and tests mirror the application, account, compatibility, composer,
prompt, review, runtime, and thread boundaries. Filesystem watchers and activity
monitors live in `App/Monitoring`; diagnostics views live in `App/Diagnostics`.
`DesktopNotificationCenter.swift` owns the macOS notification adapter and its
protocol; `DesktopUsageNotifier.swift` owns usage-alert scheduling and delivery.
`Support/FileSystemPath.swift` defines canonical path identity for catalog grouping,
review checkout checks, file links, and monitoring. Shared containment and overlap
checks compare normalized paths without filesystem access and handle the filesystem root.
Project event matching separately
retains lexical standardisation so it does not resolve symlinks for each event.
`Support/GitMetadataLocator.swift` shares canonical ancestor discovery across catalog
grouping, Git status, review checkpoints, and monitoring. Marker presence is separate
from pointer validation so damaged repositories cannot silently become folder reviews.
`Support/GitExecutable.swift` selects standalone Git from absolute PATH entries or
the standard Homebrew locations before Apple's `/usr/bin/git` launcher. Review
inspection, publication, project status, and Git test fixtures share this selection,
so an installed standalone Git works even while Xcode licence acceptance is pending.

Renderer resources are listed in `injection-manifest.json`:

| Folder | Responsibility |
| --- | --- |
| `Core` | Injection, host contracts, app-server requests, Git controls, navigation, and shared DOM helpers |
| `Accounts` | Account popover presentation, actions, and usage-reset notice |
| `Composer` | Text/image insertion, model selection, and shared preset validation, labels, and form fields |
| `Threads` | Chat overview, thread indexing, unread reconciliation, and completion indicators |
| `Todos` | To-do storage, list rendering, creation drafts, tags, images, and composer transfer |
| `Sidebar` | Project order, highlights, Git indicators, interruption indicators, and chat context-menu to-do actions |
| `Prompts` | Prompt storage, contracts, dialogs, rendering, and reordering |
| `Reviews` | Review page controls, setup, cards, and history |

`Runtime/AccountPopoverBridge.swift` owns native account-action decoding, receipt
deduplication, acknowledgement, and completion replay. It records completion before
rediscovering renderer targets; DashboardRenderer retains target discovery and mounting.
The account popover keeps its request, acknowledgement, deadline, and timer in one
pending-action record. Progress text, panel retention, and control availability
derive from that record; background snapshots do not complete requests.
`Reviews/review-presentation.js` owns review-card labels, settings descriptions,
control choices, and metrics. `review-loop-card-view.js` applies those values through
separate settings, controls, playback, and round-history renderers, retaining cached
markup so unchanged controls keep their DOM elements.

Shared page title sizes, corner radii, control height, focus color, and default top spacing live in
`Core/dashboard-theme.css`, loaded before feature styles. Injected surfaces inherit
the host font. Derive fallback surface and secondary text colors from the host
foreground and background so both light and dark themes remain legible. Prefer unboxed list rows and muted section headings; reserve borders
for inputs, dialogs, and meaningful separators. Keep unread emphasis to the dot and
title weight, with actions visible on hover and keyboard focus.

Feature controllers own mounting and teardown; views own markup and presentation.
See [architecture](architecture.md) for refresh, persistence, account transactions,
notifications and review execution, and [usage](usage.md) for user controls.
`ReviewWorkspaceCheckpoint` inspects Git checkouts and ordinary folders through
`workspace(at:)`, returning `ReviewWorkspaceState`. Its optional `git` metadata
holds the branch and clean-tree state; ordinary folders have no Git metadata.
`ReviewFolderCheckpoint` owns
folder fingerprints. `ReviewWorkspaceChecking` exposes read-only workspace and
ancestry inspection; `ReviewGitPublishing` and `ReviewGitPublisher` own remote fetch,
merge/abort, push, and upstream configuration. `ReviewLoopDriver` receives these as
separate dependencies. Both implementations use `ReviewGitCommand` for subprocesses.
`ReviewFixCheckpoint` validates finding accounting and commit ancestry; the review
coordinator owns publication intent, verification scheduling, and final state writes.
`ReviewLoopCoordinator+Controls.swift` groups settings validation, pause/resume/stop
controls, and history deletion; the main coordinator file owns round execution
and persistence.

`Core/push-controls.js` reads the open commit dialog's target and requests
`git-context` immediately through Codex's Git worker bridge. The dialog can adopt
a matching in-flight request. It applies cached results from the last five seconds
immediately and revalidates them on reopening. These requests read local metadata.
Replies are scoped to the dialog and repository generation and
canceled on navigation or teardown. Missing, failed, timed-out, or incomplete
remote metadata restores the host controls and raises a runtime warning.
`GitControlsBridge` publishes toolbar visibility and push-control compatibility observations during normal
synchronization; it does not gate the UI update or run a second Git scan.
The renderer requires the commit dialog target props, local host identity, and
three distinct command buttons belonging to one React menu. Dashboard reads
their action values independently of translated labels and guards mouse and keyboard
activation. Dashboard restores owned attributes on context changes or
teardown. Runtime warnings reach Diagnostics without rerunning unrelated probes.

`Core/project-git-actions.js` handles blank project chats and dashboard project
actions directly through the Git worker, independently of mounted chat menus. Message generation uses an ephemeral
read-only app-server session through the existing RPC client. Worker requests are
sent through Codex’s renderer client, which manages its Git MessagePort and
matches responses by request ID. Mutation requests are never retried automatically.
Teardown cancels pending requests and releases message-generation sessions.
Commit actions require a diff before and after message generation. Oversized or
missing diffs stop the action and direct the user to Codex's native commit dialog.
`Core/git-worker.js` locates the renderer client by its Git protocol markers and
owns request deadlines and cancellation for Git controls. The toolbar and overview share repository status
reads and decoding through `Core/git-status.js`.

`Core/git-toolbar.js` mounts repository actions in the header group containing
the Summary button. `codex-ui-contracts.js` finds the menu on the Summary checkout row
and verifies its branch-action component or Cancel action, conversation, host, and repository scope,
including in hidden summary panels. If Codex unmounts the panel, the toolbar
uses the selected chat’s shared repository snapshot while Summary is closed.
A click opens Summary and waits for a matching local Git scope and a mounted
menu or enabled command registration. The toolbar can reopen a replaced menu
trigger during loading. It never retries a submitted command. When Dashboard
opens Summary, it waits for the native Cancel action to clear if it appears
during handoff before restoring the closed panel. When Codex hides the Git menu with
Git-based diffs disabled, the shortcuts call the selected checkout's deferred
commit command and select the corresponding enabled action in its native dialog.
When the menu is present, shortcuts open it and select
only enabled native items; chat changes cancel pending handoffs. Button availability
uses the Dashboard repository snapshot rather than native menu tooltip hints, which
can remain stale after a commit. The catalog includes the selected Git chat in
each window even when it falls outside the recent chat limit.
A native Cancel action signals an active workflow
and disables all three buttons. The Commit and Commit & push
shortcuts open the native commit dialog and activate its enabled matching command
after verifying the dialog’s conversation, repository and host. The intermediate
menu and dialog stay hidden during this handoff. When status-summary reports
only untracked changes, the toolbar fills an empty native message field and
waits for the controlled textarea to reflect the value before selecting the
command. Other changes use native message generation.
Native menu wrappers receive temporary placement attributes while opened from the
header. Teardown restores placement, closes owned menus and removes the toolbar.
Dashboard project actions stay on the overview, show operation progress, and
refresh the repository status after completion while catalog updates catch up.
A coalesced observer repairs replacement headers, with a timer fallback for hidden
windows whose animation frames are suspended. The toolbar shares the local
remote-metadata cache and subscriptions with `push-controls.js`; its push shortcuts
require a confirmed remote, and its native Git menu also blocks Push without one.
The catalog supplies `gitActionsBlockedUntilCompletion` from `GitActionAvailability`.
It compares worktree file contents with a shared checkpoint captured at normal
response completion. The catalog groups activity by the canonical worktree root,
including tool working directories and absolute patch paths recorded in chats
outside the target checkout. A saved repository with no loaded chats participates
when a tool targets it. The first scan reads the last 1 MiB of each rollout.
Subsequent scans process all appended records in order, skipping individual lines
over 1 MiB without clearing the active turn. Linked worktrees retain separate
checkpoints. A changed
fingerprint latches the block across aborts and usage limits until a new normal
completion and no active response in the worktree. Git staging and commits preserve
the content fingerprint. Catalog refreshes reuse idle checkpoints until a recursive
filesystem event, a lifecycle change, or a 30-second fallback recheck. Running
responses and worktrees whose watch could not start are checked on each refresh.
Scans run with bounded concurrency and reuse regular-file digests while their
filesystem identity, size, mode, and modification and change times match. Checks
stop comparing after a block until a new completion. Renderer remounts preserve
the native catalog provider's checkpoints.

## Renderer contracts

Internal Codex data uses `Thread`; UI copy uses **chat** and **to-do**. Chat overview
operations, including the renderer’s `openChatOverview` entry point, use
`ChatOverview` names so they do not imply control of every dashboard page.
`RendererThread` exposes `projectID` for saved-project identity,
`checkoutPath` for the original directory,
`projectGroupPath` for grouping and Git checks, and `projectGitStatus` for
uncommitted changes and unpushed commits. `sharesGroupRepository` indicates that the
chat's checkout and its dashboard group resolve to the same repository. Saved project
assignment is independent of this grouping. Dashboard Git actions use the group's repository directly.
Preview fixtures include the same fields.

Sidebar entries mount after the outer New chat action row, outside Quick chat and
its tooltip trigger; the icon rail is excluded. Mounting and repairs share one
operation. Native macOS context-menu integration preserves Codex callbacks and
submenus; previews exercise the DOM menu path.

Composer transfer, prompt placeholders and preset defaults are described in
[architecture](architecture.md#persistence) and [usage](usage.md). Renderer popovers
receive structured usage rows and Unix reset timestamps in milliseconds; no
formatted text is parsed. To-do controllers supply project choices, retaining
removed assignments as unavailable.
The `restartForSignIn` action uses `prepareForSignIn` to prepare a signed-out
state for either a new account or reauthentication. Accounts are saved separately
through `saveCurrentAccount`.
`codex-ui-contracts.js` owns sidebar project-row selectors, metadata access, and
observed attributes. The dashboard lifecycle binds one sidebar observer and routes
mutations to project highlights, Git indicators, recency sorting, and thread refresh.
Its `sidebarThreads` contract owns thread selectors, local ID decoding, title lookup,
and mutation detection for lifecycle repair, to-do actions, and usage-limit indicators.
`review-loop-setup-view.js` owns setup markup, rendering, and settings extraction;
`review-loop-page.js` validates submissions and queues actions.
Native `ReviewProject.matches` defines project identity for controls and queues.
Each project choice includes `requiresQueue`; setup labels, annotations, and actions
use that native decision, including canonical path aliases. Setup control availability
is applied in one place after rendering, including model and folder restrictions.
`review-presentation.js` supplies shared labels independently of setup rendering.
The standalone renderer contract bundle includes `ComposerPresetSchema` so model-picker
compatibility checks use the same reasoning-effort values as preset validation.
`Composer/composer-presets.js` owns preset field markup and reading for prompts and
to-dos, using shared field markers.
Reasoning order and labels come from the shared composer preset schema and
presentation helpers. Chat rows and review model cards resolve display names and
fall back to identifiers when no display name is known. Review navigation markers and
count rules are described in the [usage guide](usage.md#review-loops).

`ReviewPageSnapshot` supplies the review page through `applyReviewPageSnapshot`;
`ReviewLoopsDocument` defines the current saved document independently of migrations.
Review display snapshots add the computed `completedRoundCount` and `isFinished`
fields to each loop; saved documents retain round and phase data without duplicating
those derived values. Required runtime and DevTools
operations have explicit implementations; test doubles supply their own stubs.
The DevTools convenience overload uses a four-second timeout.
The **Open completed chats automatically** preference retains its original
`foregroundOnTaskCompletion` storage key to preserve saved choices.

## Review-loop extension testing

With **Reload browser extension** enabled, Codex reloads the extension before live
testing and, when live verification is needed, again after building fixes. In the
everyday Chrome profile, it uses Chrome Computer Use on `chrome://extensions` and
the extension card’s **Reload** button. DevTools installation and reload tools are
reserved for explicitly temporary test profiles, where removal on restart is intended.

The agent identifies the installed extension ID and source folder before reloading,
then verifies the same ID and enabled state, refreshes affected test pages, and
reopens extension UI as needed. Persistent installations must not have the
`INSTALLED_VIA_CDP` creation flag (bit 32768). Restoring a missing registration
requires backing up its registration and storage, retaining its original folder/key,
and using **Load unpacked**. Live Chrome preferences are not edited, and Chrome is
not restarted solely to test persistence.

The globally configured `chrome-devtools` MCP server is used for read-only inventory
and debugging that requires DevTools. Chrome may ask you to approve its connection.
When debugging finishes, including on failure or cancellation, the agent disconnects
its own session, verifies its debugging socket closed, and checks that the automation
banner disappears when no other sessions remain. It leaves Chrome and your tabs open.
If safe disconnection is unavailable, it explains the remaining connection and how
to disconnect it.

If a required reload cannot be completed, the loop waits for a manual reload and
shows the reason and steps. Unavailable MCP tools are reported with any required
chat reconnect/restart or Chrome connection approval. The chat reports
`# Extension reload required` with a `## Summary` containing the browser, extension,
steps, and reason; Dashboard shows **Waiting for extension reload**. Select
**Extension reloaded — continue** after reloading to resume the same chat and round,
preserving unfinished fixes. Final review and commit checks still run before the
round can complete.

## Storage migrations

Saved-account registry version 7 drops the active-account ID from shared metadata.
The migration preserves saved accounts and still reconciles identifiers in older
formats. Each window derives its active account from its own credential file.

`PromptLibraryMigration` upgrades native version 3 presets from `light` to `low`
when loading or importing a native document. Native migration creates a backup
before rewriting. Renderer cached libraries and durable pending edits are migrated before
validation and merging, so queued edits survive an upgrade.

To-do version 9 makes the same preset conversion for versions 1–8. Version 8 added
presets; version 7 added `project` and `thread`. Older readers convert `projectTag`,
`projectBadge`, and the version 6 `chat` field. Failed migration writes leave the
stored document intact. Preference loading converts `collapsedProjects` to
`collapsedProjectPaths`, former ignored/muted paths to
`hiddenChangeIndicatorPaths`. Chat filters are `overview` (the default),
`unread`, and `changedProjects`; unrecognised saved filters use **Overview**.

Review-loop version 19 is the current saved document format. Blocked loops keep
an unfinished round and a loop-level message. Migration moves any older blocked
round summary into that message. Queued loops survive restarts while running and
waiting loops pause for reconciliation. See the [usage guide](usage.md#review-loops)
for queue controls and scheduling.

See [review-loop migration history](review-loop-migrations.md) for earlier formats
and field renames.

Confine old identifiers to migration boundaries and legacy fixtures. Retain
readers while supported installs may still contain personal data in those formats;
establish a safe migration cutoff before removing them. Existing view-preference
storage keys remain unchanged to preserve saved filters and collapsed projects.

## Testing

Review tests are split into coordinator, driver, stopping, history, workspace checkpoint,
folder checkpoint, bridge, presentation, prompts, migration, and file-store suites, with doubles in
`Reviews/ReviewLoopTestSupport.swift`. Driver tests cover app-server requests and
response decoding, including the shared `ReviewTurnStatus` enum; checkpoint tests
cover filesystem and Git inspection, and prompt and migration tests stay in their
respective suites. Coordinator integration tests check prompt selection and submission
timing against the prompt factory; literal wording expectations live in the prompt suite.
Thread fixtures live in `Threads/ThreadSummaryFixtures.swift`.

The installer runs `swift test` for the native and WebKit suite; CI also runs the
separate renderer checks below. For renderer presentation
and composer-transfer checks without a browser or UI, run
`node --test Tests/Renderer/*.test.cjs`. Web tests await to-do
save completion; they do not assume persistence finishes during a DOM event.
The WebKit harness supplies the `todo-bootstrap.js` fixture through `InjectionBundle.load`.
Its dependency factory injects the to-do store and save/transfer operation runners;
the runners observe real completion promises without rewriting controller source.
Save and transfer waiters are required calls. Other focused probes still use source
instrumentation that rejects missing or duplicate anchors.

## Visual baselines

The web suite compares wide dark, medium light, and narrow dark screenshots with
committed baselines. Snapshots use two pixels per point so Retina and headless CI
displays produce the same dimensions.

After an intentional visual change, regenerate and inspect them with:

```sh
UPDATE_VISUAL_BASELINES=1 swift test --filter DashboardVisualRegressionTests
```
