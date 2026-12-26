# Shared chat verification — 16 November 2026

Historical verification of the retired implementation. On 17 November 2026, its
production activation controls and login-session routing were removed after a
sleep/wake startup incident. These successful short-cycle tests did not verify
failure isolation. See [architecture](architecture.md#shared-chat-isolation-and-recovery)
for the current contract.

The live tests used saved Lawrence and Oluwatoyin credentials in private,
disposable homes. Existing chat databases and rollouts were not modified.
The model was selected from the live catalog (`gpt-6-luna`).

- Direct SDK test: Lawrence → Oluwatoyin → Lawrence completed three turns on
  one account-scoped, paginated chat. Later turns recalled the original random
  marker without including it in their prompts.
- Broker test: the same sequence succeeded through authenticated WebSockets,
  with one catalog row and one rollout. Each server restart checked the selected
  credential's account identity before sending the next turn.
- Desktop test: two isolated native profiles opened in Codex mode, returned
  distinct account identities, displayed the same project and chat, and read the
  same history. The second and third turns went through each desktop window's
  native `electronBridge` request channel and completed with the original marker.
- Project transition test: changing the secondary window from independent IDs
  to shared-server IDs preserved the existing registration. Creating, pinning,
  reordering, renaming, and removing a disposable project propagated through
  both native sidebars, without producing duplicate shared identities.
- Composer check: the chat was opened in each native sidebar; both composers
  were available and neither reported a workspace-settings load error.
- Regression tests exercise simultaneous sends, child-turn boundaries, steering,
  settings reads during turns, mismatched credentials, separate approval IDs,
  binary and text WebSocket messages, and exclusion of a second broker. A fake
  server's write log contains only the admitted A → B → A turns.

An early desktop test caught a private writer restart emitting `account/updated`:
Codex retired an accepted request while its turn still completed. The updated broker
kept client identity stable, read account information with each client's own
credentials, and consumed the writer's internal account-change notifications.
The successful desktop test was run after that fix.

The retired controls checked that windows were idle before restarting native
instances. A separate menu action let the user activate the feature after the
implementation turn finished. See [Shared chat windows](usage.md#shared-chat-windows)
for the current controls.

The tests left production history untouched. Distinct credentials and successful
authenticated requests confirmed which accounts handled the turns. Rounded usage
percentages could not establish exact billing.
