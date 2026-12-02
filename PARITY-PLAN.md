# Parity plan: whatsmeow_ex → everything wacli (Go whatsmeow) can do

Approved by the user 2026-12-02. Goal: the library does every wacli feature, so the always-on bridge
(`~/Projects/elixir/zakerra_wa`, wame) can replace wacli and the numbers keep one linked device instead of two.

## Idea: build primitives, not features
Most missing features are a thin call on one of five primitives. Build the primitive once, verify it live,
then each feature is a few lines plus a test. Port from upstream Go whatsmeow (`git clone --depth 1
https://github.com/tulir/whatsmeow ~/opt/whatsmeow-go`), function by function: Go is the source of
truth for node shapes, proto fields and app-state index arrays. Test against the binary-node shape Go builds.

| primitive | unlocks |
|---|---|
| **P1 app-state write**: `AppState.send_patch(session, patch_name, mutations)` (encode is in `AppState.Encode`; wire the `<iq xmlns="w:sync:app:state">` send, version bump, LTHash update, conflict refetch) | archive / unarchive, pin / unpin, mute / unmute, mark chat read / unread, star message, delete chat, clear chat, push name (`setting_pushName`), contact save, labels |
| **P2 group IQ set**: one generic group `<iq xmlns="w:g2">` set | announce-only, locked, join requests list / approve / reject, group photo, ephemeral timer, joined-groups list (builder exists, no caller) |
| **P3 peer-data request** to our own phone (`PeerDataOperationRequestMessage`) | on-demand history backfill (HISTORY_SYNC_ON_DEMAND), placeholder resend, link previews |
| **P4 status@broadcast send** | posting text / image / video status (stories) |
| **P5 MEX / GraphQL query** (Argo is in) | newsletters / channels: list, info, join, leave, follow |

Plus small direct ports: profile about (`<iq xmlns="status">`), profile picture set / remove / get
(`w:profile:picture`), `send_poll` (creation builder exists, no sender), send location / contact / sticker
as public helpers (`Whatsmeow.Content` already builds them), manual read receipts (`mark_read(session, chat, ids)`),
typing already exists (`Presence.send_chat_state`).

## Audit result (step 1, 2026-12-02) — changes the order below
Matrix: GUIDE.md §18. Two findings the primitive table above missed:
- **P0 group send of any payload**: `send_message/4` is DM-only; groups get `Send.Group.send_text/4` alone, and the
  caller must pass `:participants`. Generalise `Send.Group` to any `%Message{}` and fetch members itself
  (`Group.get_group_info`, cached). Unlocks file / react / poll / edit / revoke in groups. Do it inside step 2.
- **P1 is three parts, not one**: (a) store the phone's `APP_STATE_SYNC_KEY_SHARE` (today dropped) and request keys
  (`APP_STATE_SYNC_KEY_REQUEST` peer message) for an already-paired device; (b) per-collection version + LTHash state,
  synced from snapshot + patches, triggered by `server_sync`; (c) only then `send_patch`. Writes are impossible without
  (a) and (b).

## Progress (2026-12-02)
All steps merged (PRs #5–#13): audit, quick wins + group send of any payload, app state read/write,
group admin, profile, history backfill + placeholder resends + media retry, status, channels, plus
the old bugs found on the way. Remaining: credo/dialyzer cleanup (CI red since before this work),
then live checks on the user's own numbers through the bridge (see the rules below).

## Order (value first)
1. **Re-audit first** (1 h): GUIDE.md §18 and plan.md are partly stale (e.g. `Send.Group.send_text` exists now).
   Produce a true matrix: wacli command → library function → status (done / builder only / missing). Commit it
   into GUIDE.md §18. Everything below follows that matrix, not this list.
2. Quick wins on existing builders: `send_poll`, `get_joined_groups`, `mark_read`, public location / contact / sticker helpers.
3. P1 app-state write + its features. Biggest unlock.
4. P2 group admin. 5. Profile. 6. P3 history backfill. 7. P4 status. 8. P5 newsletters.

## Rules for the session doing this
- **Work in a git worktree** (`git worktree add ../whatsmeow_ex-parity -b feat/parity-<step>`). The live bridge
  compiles `../whatsmeow_ex` as a path dep: switching branches or leaving half-done code in the main checkout breaks
  the next bridge restart. Main checkout stays on `main`, clean.
- One branch + PR per step; merge only when `mix check` (format, credo --strict, test) is green and a review pass is done.
  Keep plan.md / GUIDE.md / README in step with what actually works.
- Tests: `mix test.unit` under `systemd-run --user --scope -p MemoryMax=1500M` (7.6 GB laptop; other work runs).
  Every new public function: one-line `@doc`, a unit test of the node / proto it builds against the Go shape.
- **Live checks only on the user's own numbers, only through the running bridge after merge** (restart
  `zakerra-wa-bridge`, both lines back `paired` in ~9 s). Never start a second process on the bridge's device
  keys in `~/.local/share/zakerra-wa`, never delete them. Test sends go saudi → voda; anything sent TO the Saudi
  number gets an answer from the ذاكرة bot. Nothing to other people, no group joins/leaves on real groups,
  no status posts, no profile changes without asking the user first (they are visible to everyone).
- Another session (`fix-memory-security-and-timing`, ذاكرة) also commits here and runs the bridge: check
  `ListAgents` + `git log` before each step, tell it before restarting the bridge.
- Report each step to the user in Egyptian Arabic, short, with test counts and what was verified live.
