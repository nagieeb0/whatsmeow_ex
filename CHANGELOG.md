# Changelog

## Unreleased: parity with the Go client (2026-12-02)

Every command of the reference Go CLI client, mapped in [GUIDE.md §18](GUIDE.md#18-whats-still-missing).

### Added
- **Groups**: any payload to a group (text, media, reaction, poll, edit, revoke), members looked up per send, LID groups
  sent with `addressing_mode="lid"` (#6). Admin: announce-only, locked, join approval, member-add mode, disappearing
  timer, join requests list / approve / reject, group photo, info from link / invite; `get_joined_groups/2` (#6, #7).
- **App state** (settings shared by linked devices): the phone's sync keys are kept, collections sync from snapshot +
  patches with every MAC checked, and `AppState.send_patch/3` writes archive, pin, mute, mark read / unread, star,
  delete chat, delete for me, push name, save contact. Changes from the phone arrive as `%Events.AppStateMutation{}` (#8).
- **Profile**: About get / set, profile picture info / set / remove, business profile (#7).
- **Polls**: `send_poll/6`, `decrypt_poll_vote/2` for incoming votes (#6, #11); template quick replies (#11).
- **Read receipts**: `mark_read/4` (#6).
- **History**: on-demand backfill (`HistorySync.request_older/3`); undecryptable messages the phone resends are
  delivered as ordinary messages; expired media re-upload (`Media.Retry.request/5`, `%Events.MediaRetry{}`) (#9).
- **Status**: text / image / video to `status@broadcast` (`Status.send/3`) (#9).
- **Channels**: list, info, follow, unfollow, mute, create, messages, shared `Whatsmeow.Mex` GraphQL client (#10);
  live updates and join / leave / mute pushes as events (#13).
- DETS backends for app state and message secrets, so a database-free host gets all of the above (#8, #11).
- `tools/go_cross_check`: runs upstream Go whatsmeow to produce and check the app-state and poll-vote fixtures.

### Fixed
- A DM to a phone number with no Signal session reached none of the contact's devices ("Waiting for this message"):
  the server refuses prekeys for `@s.whatsapp.net` devices. Phone-number DMs now go to the contact's LID, as Go does.
- App-state content MAC used op byte 2/3 instead of Go's 1/2: every real patch from the server would have failed (#8).
- Poll votes we cast were sealed with a device-suffixed JID; no other client could read them (#11).
- `Session.send_iq` returned `<iq type="error">` as success: prekeys were marked uploaded after a refusal, group
  settings reported set (#12).
- The phone's answer to a placeholder resend was dropped, and group requests named the group as sender (#9).
- Receipts for our own messages lacked `type="sender"`; we sent read receipts for our own messages (#9).
- Invite link reset, pasted invite links, typed server JIDs in IQs, Go's create-group children (#12).
- Logger metadata was dropped from every line; a flaky atom-count test (#12).

### Changed
- `Session.send_iq/3` now returns `{:error, {:iq_error, code, text}}` for an error reply (was `{:ok, node}`).
- `Receipt.build_delivery_receipt/2` takes `from_me?:`; `Group.Info` has `addressing_mode`.
- New migration: index `(jid, name, index_mac)` on `whatsmeow_app_state_mutation_macs`.
