defmodule Whatsmeow.Send do
  @moduledoc """
  Outbound message pipeline.

  Plaintext → `Whatsmeow.Proto.WaE2E` → Signal encrypt
  → `Whatsmeow.Binary` encode → frame send.

  `send_text/3` is the high-level entry point — orchestrates bundle
  lookup-or-fetch, encrypt, send, and Signal-session persistence
  against a running `Whatsmeow.Session`.

  The lower-level helpers (`build_text_message_node/4`,
  `build_e2e_text_message/1`, `generate_message_id/0`) are intentionally
  stateless so they're reusable in batch/retry paths and tests.

  Ports `whatsmeow-main/send.go` + `sendfb.go`.
  """

  require Logger

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Crypto.Curve25519
  alias Whatsmeow.IQ
  alias Whatsmeow.Media.Upload
  alias Whatsmeow.MsgSecret
  alias Whatsmeow.PreKeyBundle
  alias Whatsmeow.Retry.RecentCache
  alias Whatsmeow.Send.Group
  alias Whatsmeow.Session
  alias Whatsmeow.Signal.{Address, Decrypt, Lock, WireEncrypt}
  alias Whatsmeow.Signal.Store.Adapter
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID
  alias Whatsmeow.User
  alias Whatsmeow.User.DeviceCache

  @typedoc "Things that can go wrong on `send_text/3`."
  @type send_error ::
          :no_device
          | :not_connected
          | :no_bundle
          | :invalid_peer_jid
          | {:bundle_error, term()}
          | {:encrypt, term()}
          | {:transport, term()}

  @doc """
  Generate a unique message ID in WhatsApp Web's modern format.

  Mirrors Go's `Client.GenerateMessageID` (`whatsmeow-main/send.go:46`):

      "3EB0" || HEX(SHA256(unix_seconds_be8 || own_user || "@c.us" || random16)[0..9])

  Total length: `"3EB0"` (4) + 18-char hex (= 9 bytes of SHA256 prefix) = **22 chars**.

  The old format (`"3EB0" + hex(ms_since_epoch) + 16 random hex`, ~31 chars,
  variable length) was the deprecated `GenerateMessageID/0` in upstream Go —
  the docstring there reads "WhatsApp web has switched to using a hash of
  the current timestamp, user id and random bytes." Recipients running modern
  WhatsApp clients silently drop deliveries whose id length doesn't match
  the new format — the message gets `<ack>`-ed at the stanza layer but never
  decrypted into a visible chat bubble. This caused the "Waiting for this
  message" placeholder on every test send.
  """
  @spec generate_message_id() :: String.t()
  @spec generate_message_id(own_jid :: String.t() | nil) :: String.t()
  def generate_message_id(own_jid \\ nil) do
    unix_seconds = System.system_time(:second)
    seconds_be8 = <<unix_seconds::big-unsigned-64>>

    own_user_bytes =
      case own_jid && JID.parse(own_jid) do
        {:ok, %JID{user: user}} when is_binary(user) and user != "" ->
          user <> "@c.us"

        _ ->
          ""
      end

    random16 = :crypto.strong_rand_bytes(16)
    data = seconds_be8 <> own_user_bytes <> random16
    <<prefix9::binary-size(9), _::binary>> = :crypto.hash(:sha256, data)

    "3EB0" <> Base.encode16(prefix9, case: :upper)
  end

  @doc """
  Send `text` to `peer_jid` through the running session `server`.

  Orchestrates the full outbound pipeline:

    1. Pull the live device record from the Session GenServer.
    2. Try to load a persisted `%Whatsmeow.Signal.Session{}` for the
       peer. If found → steady-state `<enc type="msg">`. If not →
       fetch the peer's PreKey bundle (`<iq xmlns="encrypt" type="get">`)
       and bootstrap a fresh session via X3DH → `<enc type="pkmsg">`.
    3. Encode the message bytes (`build_e2e_text_message/1`), feed them
       through `Whatsmeow.Signal.WireEncrypt`, and wrap the resulting
       envelope as `<message><enc>` via `build_text_message_node/4`.
    4. Send the node, persist the advanced Signal session.

  Returns `{:ok, message_id}` so callers can correlate the matching
  inbound `<receipt>` / ack later.

  `peer_jid` may be either a `%JID{}` or its string form (e.g.
  `"4477…@s.whatsapp.net"`).
  """
  @spec send_text(pid() | String.t(), JID.t() | String.t(), String.t(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, send_error()}
  def send_text(server, peer, text, opts \\ []) when is_binary(text),
    do: send_message(server, peer, %WAWebProtobufsE2E.Message{conversation: text}, opts)

  @doc """
  Send an already-built `%WAWebProtobufsE2E.Message{}` to `peer`.

  The generic outbound entry point. `send_text/4` and the media senders are
  conveniences on top of it; everything else — reactions, edits, revokes,
  locations, contacts, polls, pins — is built with `Whatsmeow.Content` (or the
  `build_*` helpers here) and sent through this.

  The outer `<message type=…>` attribute is derived from the payload via
  `message_type/1`, because WhatsApp routes on it: a reaction announced as
  `type="text"` is accepted and then not applied.

  Returns `{:ok, message_id}`. Pass `:message_id` in `opts` to choose it yourself
  — useful when you need the id before the send (to correlate a receipt, or to
  reference the message in a follow-up edit).
  """
  @spec send_message(
          pid() | String.t(),
          JID.t() | String.t(),
          WAWebProtobufsE2E.Message.t(),
          keyword()
        ) :: {:ok, message_id :: String.t()} | {:error, send_error()}
  def send_message(server, peer, %WAWebProtobufsE2E.Message{} = message, opts \\ []) do
    with {:ok, peer_jid} <- to_jid(peer),
         {:ok, msg_id} <- route(server, peer_jid, message, opts) do
      remember_secret(server, peer_jid, msg_id, message)
      {:ok, msg_id}
    end
  end

  defp route(server, %JID{server: server_name} = group, message, opts)
       when server_name in ["g.us", "broadcast"],
       do: Group.send_message(server, group, message, opts)

  defp route(server, %JID{} = peer_jid, message, opts) do
    with {:ok, %Device{} = device} <- Session.get_device(server),
         peer_jid = own_chat(device, peer_jid),
         {:ok, our_ad_jid} <- own_identity(device, peer_jid) do
      msg_type = Keyword.get(opts, :message_type) || message_type(message)
      do_send_dm(server, device, our_ad_jid, peer_jid, message, msg_type, opts)
    end
  end

  # Go's `SendMessage` (`send.go:403-405`): a payload carrying a messageSecret (a
  # poll, an event) is stored under our own JID, so votes and responses to it
  # can be decrypted when they come back. Same key shape as the inbound path in
  # `Session.maybe_store_message_secret/3`.
  defp remember_secret(server, %JID{} = chat, msg_id, %WAWebProtobufsE2E.Message{
         messageContextInfo: %{messageSecret: secret}
       })
       when is_binary(secret) and secret != "" do
    with {:ok, %Device{jid: our_jid}} when is_binary(our_jid) <- Session.get_device(server) do
      MsgSecret.Store.put(our_jid, JID.to_string(chat), our_jid, msg_id, secret)
    end

    :ok
  end

  defp remember_secret(_server, _chat, _msg_id, _message), do: :ok

  @doc """
  The `<message type=…>` attribute for a payload.

  Only three values are produced: `"reaction"`, `"poll"`, and `"text"`.

  Upstream Go's `getTypeFromMessage` also emits `"media"` for image/video/audio/
  document payloads — **we deliberately do not**. Sending a media DM with
  `type="media"` here was a silent delivery killer: the server accepts the stanza
  with `<ack class="message">` and the recipient's phone never renders the
  message. `send_media/5` has used `"text"` for that reason since it was found,
  and this function matches it so `send_message/4` behaves identically.

  Reactions and polls genuinely do need their own type — a reaction announced as
  `type="text"` is accepted and then never applied — so those two are honoured.

  Wrappers (view-once, ephemeral, document-with-caption) are unwrapped first: the
  type comes from what is inside, not from the wrapper.
  """
  @spec message_type(WAWebProtobufsE2E.Message.t()) :: String.t()
  def message_type(%WAWebProtobufsE2E.Message{} = msg) do
    case unwrap_for_type(msg) do
      %WAWebProtobufsE2E.Message{reactionMessage: r, encReactionMessage: er}
      when not is_nil(r) or not is_nil(er) ->
        "reaction"

      %WAWebProtobufsE2E.Message{pollCreationMessage: p, pollUpdateMessage: u}
      when not is_nil(p) or not is_nil(u) ->
        "poll"

      _ ->
        "text"
    end
  end

  @doc false
  @spec unwrap_for_type(WAWebProtobufsE2E.Message.t()) :: WAWebProtobufsE2E.Message.t()
  def unwrap_for_type(%WAWebProtobufsE2E.Message{viewOnceMessage: %{message: inner}})
      when not is_nil(inner),
      do: unwrap_for_type(inner)

  def unwrap_for_type(%WAWebProtobufsE2E.Message{viewOnceMessageV2: %{message: inner}})
      when not is_nil(inner),
      do: unwrap_for_type(inner)

  def unwrap_for_type(%WAWebProtobufsE2E.Message{viewOnceMessageV2Extension: %{message: inner}})
      when not is_nil(inner),
      do: unwrap_for_type(inner)

  def unwrap_for_type(%WAWebProtobufsE2E.Message{ephemeralMessage: %{message: inner}})
      when not is_nil(inner),
      do: unwrap_for_type(inner)

  def unwrap_for_type(%WAWebProtobufsE2E.Message{documentWithCaptionMessage: %{message: inner}})
      when not is_nil(inner),
      do: unwrap_for_type(inner)

  def unwrap_for_type(%WAWebProtobufsE2E.Message{} = msg), do: msg

  # Full multi-device E2E fanout. WhatsApp's multi-device protocol won't
  # deliver a single `<message><enc>` — it requires `<message><participants>`
  # with one `<to jid="<device_jid>"><enc>...</enc></to>` child per device
  # of the recipient AND each of OUR other devices (encrypted to a
  # `DeviceSentMessage` wrapper so they show "sent from your other
  # device" in the WhatsApp Web / Desktop UI). Without that wrapper the
  # server accepts the stanza with an `<ack class="message" phash=…>`
  # but silently drops delivery — the recipient phone never buzzes.
  # Mirrors Go's `sendDM` + `prepareMessageNode` + `encryptMessageForDevices`
  # (`whatsmeow-main/send.go:841,1156,1261`).
  #
  # `msg_type` is the outer `<message type="…">` attribute — `"text"` for
  # plain text, `"media"` for image/video/audio/document. Same fanout shape
  # in either case (Go's `sendDM` doesn't branch on payload kind).
  defp do_send_dm(
         server,
         %Device{} = device,
         %JID{} = our_ad_jid,
         %JID{} = peer_jid,
         %WAWebProtobufsE2E.Message{} = inner_proto,
         msg_type,
         opts
       )
       when is_binary(msg_type) do
    ctx = %{
      to: peer_jid,
      message: inner_proto,
      device_id: device.client_id || device.jid,
      opts: opts
    }

    case Whatsmeow.Plugin.run(:send, ctx) do
      {:ok, %{message: %WAWebProtobufsE2E.Message{} = final} = out} ->
        to = plugin_recipient(out, peer_jid)
        msg_id = Keyword.get_lazy(opts, :message_id, fn -> generate_message_id(device.jid) end)

        # One call, not two: asking "are we offline?" and then recording the send
        # would be two round-trips into the session on every message. In sandbox
        # mode nothing is resolved, encrypted, or put on a wire — the consumer's
        # receive→reply path still runs, only the far end is missing. See
        # `Whatsmeow.Testing`.
        case Session.record_if_offline(server, to, final, msg_id) do
          :recorded ->
            {:ok, msg_id}

          :live ->
            live_send_dm(
              server,
              device,
              our_ad_jid,
              to,
              final,
              msg_type,
              Keyword.put(opts, :message_id, msg_id)
            )
        end

      {:halt, reason} ->
        {:error, {:halted, reason}}
    end
  end

  # A plugin may rewrite the recipient, but it has to hand back something we can
  # address. Anything else (a string, a nil, a typo) falls back to the original
  # rather than crashing the send with a CaseClauseError.
  defp plugin_recipient(%{to: %JID{} = to}, _original), do: to

  defp plugin_recipient(%{to: to}, original) when is_binary(to) do
    case JID.parse(to) do
      {:ok, %JID{} = jid} -> jid
      _ -> original
    end
  end

  defp plugin_recipient(_out, original), do: original

  defp live_send_dm(
         server,
         %Device{} = device,
         %JID{} = our_ad_jid,
         %JID{} = chat,
         %WAWebProtobufsE2E.Message{} = inner_proto,
         msg_type,
         opts
       ) do
    timeout = Keyword.get(opts, :device_timeout, 10_000)

    {peer_jid, our_ad_jid} =
      lid_addressing(device, chat, our_ad_jid, peer_lid(server, chat, timeout))

    plaintext =
      inner_proto |> WAWebProtobufsE2E.Message.encode() |> IO.iodata_to_binary()

    dsm_plaintext =
      %WAWebProtobufsE2E.Message{
        deviceSentMessage: %WAWebProtobufsE2E.DeviceSentMessage{
          destinationJID: JID.to_string(peer_jid),
          message: inner_proto
        }
      }
      |> WAWebProtobufsE2E.Message.encode()
      |> IO.iodata_to_binary()

    with {:ok, all_devices} <-
           User.get_user_devices(server, [peer_jid, JID.to_non_ad(our_ad_jid)], timeout: timeout),
         devices = strip_self_and_hosted(all_devices, our_ad_jid),
         :ok <- guard_have_devices(devices) do
      our_bare_user = our_ad_jid.user

      # **One prekey IQ for the whole fanout, not one per device.**
      #
      # `IQ.build_prekeys_get/2` has always taken a list — upstream Go asks for
      # every sessionless device in a single `<iq xmlns="encrypt">` — and this
      # asked for one JID at a time, inside a `Task.async_stream` worker, with
      # the whole stanza blocked until the slowest of them answered.
      #
      # It is an optimisation with a fallback and not a new path: anything the
      # batch does not cover falls through to the per-device fetch below
      # unchanged, so a response in a shape we do not recognise costs a round
      # trip rather than a message.
      opts = Keyword.put(opts, :bundles, prefetch_bundles(server, device, devices, opts, timeout))

      edit_attr = edit_attribute(inner_proto)

      {participant_nodes, any_pkmsg} =
        parallel_fanout(
          devices,
          fn ad_jid ->
            pt = plaintext_for(ad_jid, our_bare_user, dsm_plaintext, plaintext)
            {ad_jid, encrypt_plaintext_for_peer(server, device, ad_jid, pt, opts)}
          end,
          enc_attrs(msg_type, inner_proto, edit_attr)
        )

      case Enum.reverse(participant_nodes) do
        [] ->
          {:error, :no_devices_encrypted}

        participant_nodes ->
          msg_id =
            Keyword.get_lazy(opts, :message_id, fn -> generate_message_id(device.jid) end)

          msg_node =
            build_dm_message_node(
              peer_jid,
              msg_id,
              participant_nodes,
              device,
              any_pkmsg,
              msg_type,
              inner_proto
            )

          msg_node = attach_tctoken(msg_node, device.jid, peer_jid)

          server
          |> Session.send_node(msg_node)
          |> dm_sent(server, device, peer_jid, msg_id, plaintext, msg_type)
      end
    end
  end

  # **A phone-number DM is sent to the contact's LID, as our LID.**
  #
  # Go's `SendMessage` (`whatsmeow-main/send.go:324-346`) swaps a `@s.whatsapp.net`
  # destination for its LID before the fanout, so the device list, the prekey
  # IQ and every `<to>` name `@lid` devices. The server now refuses a prekey IQ
  # for a phone-number device (`400 bad-request`, or the device left out of a
  # batch answer, which this file reads as `:no_bundle`), so a contact we had no
  # session with got a message none of their devices could open. Go gates this on
  # `LIDMigrationTimestamp`, which this library does not record; a contact the
  # server gives no LID for, or a device paired before `device.lid` was stored,
  # keeps the phone-number path. Peer messages never come through here.
  @doc false
  @spec lid_addressing(Device.t(), JID.t(), JID.t(), JID.t() | nil) :: {JID.t(), JID.t()}
  def lid_addressing(
        %Device{} = device,
        %JID{server: "s.whatsapp.net"} = pn,
        %JID{} = our_ad_jid,
        %JID{server: "lid"} = lid
      ) do
    case own_identity(device, lid) do
      {:ok, %JID{server: "lid"} = own_lid} -> {JID.to_non_ad(lid), own_lid}
      _ -> {pn, our_ad_jid}
    end
  end

  def lid_addressing(_device, peer, our_ad_jid, _lid), do: {peer, our_ad_jid}

  # `Whatsmeow.LIDMap` first, one usync on a miss (`User.resolve_lid/3`); nil when unknown.
  defp peer_lid(server, %JID{server: "s.whatsapp.net"} = pn, timeout) do
    case User.resolve_lid(server, [JID.to_non_ad(pn)], timeout: timeout) do
      {:ok, [%{lid: %JID{} = lid}]} -> lid
      _ -> nil
    end
  end

  defp peer_lid(_server, _peer, _timeout), do: nil

  # Our own other devices get the `DeviceSentMessage` wrapper; the peer's get the message.
  defp plaintext_for(%JID{user: user}, user, dsm_plaintext, _plaintext), do: dsm_plaintext
  defp plaintext_for(_ad_jid, _our_user, _dsm_plaintext, plaintext), do: plaintext

  defp dm_sent(:ok, server, device, peer_jid, msg_id, plaintext, msg_type) do
    # Sessions are already persisted — `encrypt_plaintext_for_peer/5`
    # stores each one inside the lock it encrypted under. Writing them
    # again here would clobber anything the receive path stored while
    # this send was on the wire.
    _ =
      RecentCache.put(
        # Keyed on the canonical identity, bare, so the retry lookup
        # below finds it whichever address the receipt arrives from.
        Address.session_key(JID.to_non_ad(peer_jid)),
        msg_id,
        plaintext,
        msg_type
      )

    # Ask the server to vouch for us to this contact, so the *next*
    # send has a token to attach. Fire-and-forget — a failure here
    # must not fail a send that already went out.
    _ = Whatsmeow.PrivacyToken.issue_async(server, device.jid, peer_jid)

    {:ok, msg_id}
  end

  defp dm_sent({:error, reason}, _server, _device, _peer_jid, _msg_id, _plaintext, _msg_type),
    do: {:error, {:transport, reason}}

  defp build_participant_node(%JID{} = ad_jid, envelope, enc_type, enc_attrs \\ %{})
       when enc_type in ["msg", "pkmsg"] and is_map(enc_attrs) do
    Node.new("to", %{"jid" => ad_jid}, [
      Node.new("enc", Map.merge(%{"v" => "2", "type" => enc_type}, enc_attrs), envelope)
    ])
  end

  @doc false
  @spec edit_attribute(WAWebProtobufsE2E.Message.t()) :: String.t() | nil
  def edit_attribute(%WAWebProtobufsE2E.Message{} = msg), do: do_edit_attribute(msg)

  # **The `edit` attribute, and why removing a reaction could never work.**
  #
  # Mirrors Go's `getEditAttribute` (`whatsmeow-main/send.go:1030-1056`); the
  # wire values are `types.EditAttribute` (`types/message.go:59-64`). A
  # reaction whose text is empty is not an empty reaction — it is a *revoke* of
  # the one already there, and the server only reads it as one when the stanza
  # says `edit="7"`. `Whatsmeow.send_reaction/6` has documented `""` as the
  # removal path the whole time while sending nothing the server could act on.
  defp do_edit_attribute(%WAWebProtobufsE2E.Message{editedMessage: %{message: inner}})
       when not is_nil(inner),
       do: do_edit_attribute(inner)

  defp do_edit_attribute(%WAWebProtobufsE2E.Message{reactionMessage: %{text: ""}}), do: "7"

  defp do_edit_attribute(%WAWebProtobufsE2E.Message{pinInChatMessage: pin}) when not is_nil(pin),
    do: "2"

  defp do_edit_attribute(%WAWebProtobufsE2E.Message{protocolMessage: %{key: key, type: type}})
       when not is_nil(key) do
    case {type, key} do
      {:REVOKE, %{fromMe: true}} -> "7"
      {:REVOKE, _} -> "8"
      {:MESSAGE_EDIT, _} -> "1"
      _ -> nil
    end
  end

  defp do_edit_attribute(%WAWebProtobufsE2E.Message{}), do: nil

  # **`decrypt-fail="hide"` — the one enc attribute Go sets for reactions.**
  #
  # `whatsmeow-main/send.go:1195-1200`: an edit, a reaction, or a poll vote
  # tells the recipient to say nothing at all if it cannot decrypt, rather than
  # draw a "waiting for this message" placeholder in the middle of a thread for
  # something that was only ever an emoji. This library had no path for enc
  # attributes at all, so none of the three carried it.
  @doc false
  @spec enc_attrs(String.t(), WAWebProtobufsE2E.Message.t(), String.t() | nil) :: %{
          optional(String.t()) => String.t()
        }
  def enc_attrs(msg_type, %WAWebProtobufsE2E.Message{} = msg, edit_attr) do
    hide? = msg_type == "reaction" or not is_nil(msg.pollUpdateMessage) or not is_nil(edit_attr)

    %{}
    |> then(&if hide?, do: Map.put(&1, "decrypt-fail", "hide"), else: &1)
    |> then(fn attrs ->
      case enc_media_type(msg) do
        nil -> attrs
        type -> Map.put(attrs, "mediatype", type)
      end
    end)
  end

  # **The second thing a list needs, and the `<biz>` node is only the first.**
  #
  # Go's `getMediaTypeFromMessage` (`whatsmeow-main/send.go:928-978`) names a
  # `listMessage` and the three tap-reply shapes, and `send.go:1182` puts that
  # name on every `<enc>` as `mediatype`. So a list is announced three times —
  # `type="text"` on the message, `mediatype="list"` on the envelopes, and
  # `<biz><list v="2" type="single_select"/></biz>` beside them — and the probe
  # that found "a linked device cannot send a list" supplied none of them.
  #
  # **Image, video, audio and document are deliberately left out**, although Go
  # names those too. `message_type/1` already documents why this library does
  # not follow Go into `type="media"` — it was a silent delivery killer here —
  # and media currently works. Adding an attribute to a path that works, on the
  # strength of a symmetry argument, is how that one was broken the first time.
  defp enc_media_type(%WAWebProtobufsE2E.Message{} = msg) do
    case unwrap_for_type(msg) do
      %{listMessage: m} when not is_nil(m) -> "list"
      %{listResponseMessage: m} when not is_nil(m) -> "list_response"
      %{buttonsResponseMessage: m} when not is_nil(m) -> "buttons_response"
      %{interactiveResponseMessage: m} when not is_nil(m) -> "native_flow_response"
      _ -> nil
    end
  end

  defp build_dm_message_node(
         %JID{} = peer_jid,
         msg_id,
         participant_nodes,
         %Device{} = device,
         include_identity?,
         msg_type,
         message
       )
       when is_binary(msg_type) do
    edit_attr = message && edit_attribute(message)
    # Mirror Go's `prepareMessageNode` (`whatsmeow-main/send.go:1185`) — id /
    # type / to, plus `edit` when the payload is a revoke, an edit or a pin
    # (`send.go:1193`). **No `addressing_mode`:** Go sets that one only on the
    # group path (`send.go:307-313`); a 1:1 LID send carries the LID in `to`
    # and nothing else, and the identity it is sent under is chosen by
    # `own_identity/2`.
    #
    # `phash` is server-side: it's the value the server *returns* on the
    # `<ack>`. Including `phash` as an outbound attr makes the stanza invalid
    # against WhatsApp's SMAX schema and the server replies
    # `<ack class="message" error="479">` (smax-invalid) without delivering.
    # Took an hour to spot.
    attrs = %{
      "id" => msg_id,
      "type" => msg_type,
      "to" => JID.to_non_ad(peer_jid)
    }

    attrs = if edit_attr, do: Map.put(attrs, "edit", edit_attr), else: attrs

    participants_node = Node.new("participants", %{}, participant_nodes)
    children = [participants_node]

    # `<device-identity>` is required whenever any per-device envelope
    # used `pkmsg` (first contact / X3DH). Tells the receiving end how
    # to verify our identity key chain. Mirrors Go's
    # `makeDeviceIdentityNode` (`send.go:1250`).
    children =
      if include_identity?,
        do: children ++ [device_identity_node(device)],
        else: children

    Node.new("message", attrs, children ++ declaration_nodes(msg_type, message))
  end

  # **What the payload *is*, said out loud on the stanza.**
  #
  # Go's `getMessageContent` (`whatsmeow-main/send.go:1110-1152`) appends two
  # more children that this function never sent: a `<meta polltype=…>` for a
  # poll, and a `<biz>` naming the interactive kind for buttons and lists. They
  # are how the recipient's client learns that the encrypted payload is
  # something other than a message to print.
  #
  # Without them all three surfaces are **accepted and drawn as nothing** — the
  # server returns a message id, no `ack` error ever arrives, and no button,
  # list or poll appears on any screen. Measured twice from this library on 20
  # September 2026 and written up as "a linked device cannot send buttons",
  # which was reading a missing node as a platform rule.
  @doc false
  @spec declaration_nodes(String.t(), WAWebProtobufsE2E.Message.t() | nil) :: [Node.t()]
  def declaration_nodes(msg_type, message) do
    Enum.reject([poll_node(msg_type, message), biz_node(message)], &is_nil/1)
  end

  defp poll_node("poll", %WAWebProtobufsE2E.Message{} = message),
    do: Node.new("meta", %{"polltype" => poll_type(message)}, [])

  defp poll_node(_msg_type, _message), do: nil

  defp biz_node(%WAWebProtobufsE2E.Message{} = message) do
    case button_type(message) do
      nil -> nil
      kind -> Node.new("biz", %{}, [Node.new(kind, button_attrs(message), [])])
    end
  end

  defp biz_node(_message), do: nil

  @doc false
  @spec poll_type(WAWebProtobufsE2E.Message.t()) :: String.t()
  def poll_type(%WAWebProtobufsE2E.Message{pollUpdateMessage: vote}) when not is_nil(vote),
    do: "vote"

  def poll_type(%WAWebProtobufsE2E.Message{}), do: "creation"

  @doc false
  @spec button_type(WAWebProtobufsE2E.Message.t()) :: String.t() | nil
  def button_type(%WAWebProtobufsE2E.Message{} = message) do
    # Mirrors Go's `getButtonTypeFromMessage` (`send.go:982-1002`). `templateMessage`
    # is deliberately absent there too — it carries its buttons inside the payload.
    case unwrap_for_type(message) do
      %{buttonsMessage: m} when not is_nil(m) -> "buttons"
      %{buttonsResponseMessage: m} when not is_nil(m) -> "buttons_response"
      %{listMessage: m} when not is_nil(m) -> "list"
      %{listResponseMessage: m} when not is_nil(m) -> "list_response"
      %{interactiveResponseMessage: m} when not is_nil(m) -> "interactive_response"
      _ -> nil
    end
  end

  @doc false
  @spec button_attrs(WAWebProtobufsE2E.Message.t()) :: %{optional(String.t()) => String.t()}
  def button_attrs(%WAWebProtobufsE2E.Message{} = message) do
    # Only a list carries any (`send.go:1004-1021`): `type` is the `ListType`
    # enum name lowercased, which is what the client switches its renderer on.
    case unwrap_for_type(message) do
      %{listMessage: %{listType: type}} when not is_nil(type) ->
        %{"v" => "2", "type" => type |> to_string() |> String.downcase()}

      _ ->
        %{}
    end
  end

  # Attach the recipient's trusted-contact token, when we hold an unexpired one.
  #
  # Without this the server accepts the stanza (`<ack class="message">`) but the
  # application layer rejects it with error 463 and the message is never
  # delivered — a silent failure that looks exactly like success. Mirrors Go's
  # `sendDM` tctoken branch (`whatsmeow-main/send.go:870`).
  defp attach_tctoken(%Node{} = msg_node, our_jid, %JID{} = peer_jid)
       when is_binary(our_jid) do
    with true <- Whatsmeow.PrivacyToken.eligible?(peer_jid),
         {:ok, token} <- fetch_tctoken(our_jid, peer_jid) do
      %Node{msg_node | content: Node.children(msg_node) ++ [Node.new("tctoken", %{}, token)]}
    else
      _ -> msg_node
    end
  end

  defp attach_tctoken(msg_node, _our_jid, _peer_jid), do: msg_node

  # A token received before DMs went out by LID is filed under the phone number.
  defp fetch_tctoken(our_jid, %JID{server: "lid"} = lid) do
    with :not_found <- Whatsmeow.PrivacyToken.fetch(our_jid, lid),
         %JID{} = pn <- Whatsmeow.LIDMap.pn_for(lid) do
      Whatsmeow.PrivacyToken.fetch(our_jid, pn)
    else
      {:ok, _token} = found -> found
      _ -> :not_found
    end
  end

  defp fetch_tctoken(our_jid, peer_jid), do: Whatsmeow.PrivacyToken.fetch(our_jid, peer_jid)

  @doc false
  @spec device_identity_node(Device.t()) :: Node.t()
  def device_identity_node(%Device{} = device) do
    bytes =
      %WAAdv.ADVSignedDeviceIdentity{
        details: device.adv_details,
        accountSignature: device.adv_account_sig,
        accountSignatureKey: device.adv_account_sig_key,
        deviceSignature: device.adv_device_sig
      }
      |> WAAdv.ADVSignedDeviceIdentity.encode()
      |> IO.iodata_to_binary()

    Node.new("device-identity", %{}, bytes)
  end

  # **Which devices actually need a bundle, asked once, answered once.**
  #
  # A device with a live Signal session needs nothing, and must not be asked:
  # fetching a bundle *consumes* one of the peer's one-time prekeys, so an
  # unconditional batch would burn their keys to learn what we already knew.
  #
  # The local session lookup is repeated inside `encrypt_plaintext_for_peer/5`
  # a moment later. That is deliberate — it is an indexed read against Postgres
  # on the same node, and trading one of those for N websocket round-trips to
  # WhatsApp is the entire point.
  defp prefetch_bundles(server, %Device{} = device, devices, opts, timeout) do
    case Enum.filter(devices, &wants_bundle?(device, &1, opts)) do
      [] -> %{}
      [_single] -> %{}
      peers -> batch_bundles(server, peers, timeout)
    end
  end

  # One device is not a batch — asking here would only move the same round trip
  # earlier and lose the `Task` that was carrying it.
  defp wants_bundle?(%Device{} = device, %JID{} = peer, opts) do
    cond do
      DeviceCache.no_bundle?(peer) -> false
      Keyword.get(opts, :force_new_session, false) -> true
      true -> load_session(device.jid, Address.session_key(peer)) == :not_found
    end
  rescue
    # arch: a store that is not up is not a reason to skip the send; the
    # per-device path will reach the same conclusion on its own, and the only
    # thing this answers is whether to prefetch a bundle.
    _ -> false
  end

  defp batch_bundles(server, peers, timeout) do
    iq = IQ.build_prekeys_get(Enum.map(peers, &JID.to_string/1))

    case Session.send_iq(server, iq, timeout) do
      {:ok, response} -> bundles_from_response(peers, response)
      # The IQ itself failed. Say nothing about any device — every one of them
      # falls through to the per-device fetch, exactly as before.
      _ -> %{}
    end
  rescue
    _ -> %{}
  catch
    :exit, _ -> %{}
  end

  @doc """
  One `<iq>` of prekey bundles, indexed by the device each belongs to.

  Public because it carries the two decisions worth asserting and neither is
  reachable through `send_text/3`: that the index is **device-aware**, and that
  a device we asked about and the server did not name is `:no_bundle` rather
  than missing.
  """
  @spec bundles_from_response([JID.t()], Node.t()) :: map()
  def bundles_from_response(peers, response) do
    {:ok, pairs} = PreKeyBundle.from_iq_response(response)

    answered = Map.new(pairs, fn {jid, result} -> {bundle_key(jid), result} end)

    # **A device we asked about and the server did not name has no bundle.**
    #
    # That is the same `:no_bundle` the single fetch derives from an empty
    # `pick_bundle/2`, and deriving it here is what keeps an unlinked companion
    # from costing an extra round trip on the first message of every
    # conversation.
    Enum.reduce(peers, answered, fn peer, acc ->
      Map.put_new(acc, bundle_key(peer), {:error, :no_bundle})
    end)
  rescue
    # A response in a shape we do not recognise says nothing about any device.
    # Every one of them falls through to the per-device fetch, as before.
    _ -> %{}
  end

  # Device-aware, unlike `pick_bundle/2`'s `jids_match?/2`. That one compares
  # the user part alone, which is right when a response concerns one device and
  # silently wrong when it concerns four of the same person's.
  defp bundle_key(%JID{user: user, device: device}), do: {user, device || 0}
  defp bundle_key(_jid), do: nil

  defp strip_self_and_hosted(devices, %JID{user: own_user, device: own_device}) do
    Enum.reject(devices, fn ad ->
      hosted_server?(ad.server) or (ad.user == own_user and ad.device == own_device)
    end)
  end

  defp hosted_server?(server),
    do: server == JID.hosted_server() or server == JID.hosted_lid_server()

  defp guard_have_devices([]), do: {:error, :no_devices_resolved}
  defp guard_have_devices(_), do: :ok

  defp parse_device_jid(jid_str) when is_binary(jid_str) do
    case JID.parse(jid_str) do
      {:ok, %JID{} = j} -> {:ok, j}
      _ -> {:error, :no_device}
    end
  end

  defp parse_device_jid(_), do: {:error, :no_device}

  # **Which of our two identities a send is made under.**
  #
  # Mirrors Go's `SendMessage` (`whatsmeow-main/send.go:322-323`): a message
  # addressed to a `@lid` peer is sent as our own LID, not our phone number.
  # Everything the fanout keys on follows from this one value — the device list
  # we ask `usync` for (`send.go:858` passes `ownID.ToNonAD()`), which devices
  # get the `DeviceSentMessage` copy rather than the plaintext, and which ones
  # `strip_self_and_hosted/2` removes.
  #
  # Addressing a LID envelope under our phone-number identity is what the
  # server answers with `ack error=400`, and that ack is why this library's
  # callers had all been resolving LID → phone before sending. That workaround
  # delivers a text fine and quietly breaks anything carrying a `MessageKey`:
  # the key then names an address the peer's own chat is not filed under, and a
  # reaction or a poll vote against it is *accepted* and drawn as nothing.
  #
  # `device.lid` is the canonical `user.agent:device@lid` string the server
  # handed us at pair time (`Whatsmeow.Pair`, `Whatsmeow.Login.lid_attr/1`), so
  # it already carries our device id. A device paired before that field was
  # stored has `nil` here and keeps the old behaviour.
  defp own_identity(%Device{lid: lid}, %JID{server: server})
       when is_binary(lid) and lid != "" and server == "lid" do
    parse_device_jid(lid)
  end

  defp own_identity(%Device{jid: jid}, %JID{}), do: parse_device_jid(jid)

  # A send to our own number ("Message yourself") needs no special case: the
  # fanout above already skips this device and wraps the copy for each of our
  # other devices in a `DeviceSentMessage` naming our own chat, as Go's
  # `encryptMessageForDevices` does (`send.go:1330-1336`, no self guard there).

  # Our own phone number is addressed by our LID: the phone's "Message yourself"
  # chat lives there, and a copy sent to the phone-number address is first refused
  # with a retry receipt from our own phone (seen live 2026-12-05).
  defp own_chat(%Device{jid: jid, lid: lid}, %JID{server: "s.whatsapp.net", user: user} = peer)
       when is_binary(lid) and lid != "" do
    with {:ok, %JID{user: ^user}} <- parse_device_jid(jid),
         {:ok, %JID{} = own_lid} <- parse_device_jid(lid) do
      JID.to_non_ad(own_lid)
    else
      _ -> peer
    end
  end

  defp own_chat(_device, peer), do: peer

  # --- prekey bundle fetch -----------------------------------------------

  @doc """
  Fetch a `%PreKeyBundle{}` for `peer` via a synchronous `<iq>` round-trip.

  Public so callers (e.g. higher-level send orchestrators or tests)
  can preload bundles outside of `send_text/3`.
  """
  @spec fetch_prekey_bundle(pid() | String.t(), JID.t(), non_neg_integer()) ::
          {:ok, PreKeyBundle.t()} | {:error, send_error()}
  def fetch_prekey_bundle(server, %JID{} = peer, timeout \\ 30_000) do
    iq = IQ.build_prekeys_get([JID.to_string(peer)])

    with {:ok, response} <- request_bundle(server, iq, timeout),
         {:ok, bundles} <- PreKeyBundle.from_iq_response(response),
         {:ok, %PreKeyBundle{} = bundle} <- pick_bundle(bundles, peer) do
      {:ok, bundle}
    end
  end

  defp request_bundle(server, iq, timeout) do
    case Session.send_iq(server, iq, timeout) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, {:bundle_error, reason}}
    end
  end

  defp pick_bundle([], _peer), do: {:error, :no_bundle}

  defp pick_bundle(bundles, peer) do
    case Enum.find(bundles, fn {jid, _} -> jids_match?(jid, peer) end) || List.first(bundles) do
      {_jid, %PreKeyBundle{} = bundle} -> {:ok, bundle}
      {_jid, {:error, reason}} -> {:error, {:bundle_error, reason}}
      _ -> {:error, :no_bundle}
    end
  end

  defp jids_match?(%JID{user: u}, %JID{user: u}), do: true
  defp jids_match?(_, _), do: false

  # --- session + identity lookup -----------------------------------------

  defp load_session_and_identity(our_jid, their_id, override) do
    case load_session(our_jid, their_id) do
      {:ok, sess} ->
        case override || load_identity_pub(our_jid, their_id) do
          pub when is_binary(pub) and byte_size(pub) == 32 -> {:ok, sess, pub}
          _ -> :no_session
        end

      :not_found ->
        :no_session

      {:error, _} ->
        :no_session
    end
  end

  defp load_session(our_jid, their_id),
    do: Adapter.load_session(our_jid, their_id)

  # Through the adapter, not straight to the Repo. Reading identity keys from
  # Postgres here while `Whatsmeow.Signal.Decrypt` reads them from whatever store
  # is configured gives the send and receive paths two different answers for the
  # same peer — under the DETS adapter the send path would find nothing and fall
  # back to a needless X3DH on every message.
  defp load_identity_pub(our_jid, their_id),
    do: Adapter.load_identity(our_jid, their_id)

  @doc false
  @spec to_jid(term()) :: {:ok, JID.t()} | {:error, :invalid_peer_jid}
  def to_jid(%JID{} = j), do: {:ok, j}

  def to_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, %JID{} = j} -> {:ok, j}
      _ -> {:error, :invalid_peer_jid}
    end
  end

  def to_jid(_), do: {:error, :invalid_peer_jid}

  # --- low-level builders (unchanged signatures, kept stateless) ---------

  @doc """
  Wrap an already-encrypted Signal envelope as a `<message><enc>` Node
  ready to send. `enc_type` is `"msg"` for steady-state (post-first-message)
  or `"pkmsg"` for first-contact (X3DH bootstrap).

  Mirrors Go's `<message id type to><enc v="2" type="msg|pkmsg">…</enc></message>`
  shape from `whatsmeow-main/send.go#sendDM`.
  """
  @spec build_text_message_node(
          to :: JID.t(),
          message_id :: String.t(),
          envelope :: binary(),
          enc_type :: String.t()
        ) :: Node.t()
  def build_text_message_node(%JID{} = to, message_id, envelope, enc_type)
      when is_binary(message_id) and is_binary(envelope) and enc_type in ["msg", "pkmsg"] do
    Node.new(
      "message",
      %{
        "id" => message_id,
        "type" => "text",
        "to" => to
      },
      [
        Node.new(
          "enc",
          %{"v" => "2", "type" => enc_type},
          envelope
        )
      ]
    )
  end

  @doc """
  Build a `WAWebProtobufsE2E.Message` carrying a plain text body.

  WhatsApp encodes a simple text message as the `conversation` field of
  the top-level `WAWebProtobufsE2E.Message`. This helper hides the
  protobuf shape from the caller.
  """
  @spec build_e2e_text_message(String.t()) :: binary()
  def build_e2e_text_message(text) when is_binary(text) do
    WAWebProtobufsE2E.Message
    |> struct(%{conversation: text})
    |> WAWebProtobufsE2E.Message.encode()
    |> IO.iodata_to_binary()
  end

  # --- Message-action builders (Edit / Revoke / Reaction / Poll) ----------
  #
  # All return a `%WAWebProtobufsE2E.Message{}` (unmarshalled). The caller
  # is expected to feed it through the regular send pipeline (which
  # marshals + encrypts). Mirrors Go's `BuildEdit` / `BuildRevoke` /
  # `BuildReaction` / `BuildPollCreation` in `send.go` + `msgsecret.go`.

  @doc """
  Build a `MessageKey` proto identifying a previously-sent message.

  `chat`   — the chat JID (1:1 peer or group).
  `sender` — the original sender's JID. Pass `nil` (or an empty `%JID{}`)
             when the message was sent by us; pass a peer JID when revoking
             someone else's message as a group admin.
  `own_users` — our own bare users (phone **and** LID), so that naming
             ourselves explicitly is read as `fromMe: true`. See `own_users/1`.

  Mirrors Go's `Client.BuildMessageKey` (`send.go:488`).
  """
  @spec build_message_key(JID.t() | String.t(), JID.t() | nil, String.t(), [String.t()]) ::
          WACommon.MessageKey.t()
  # arch: documented by the `@doc` above — `own_users` only widened the arity.
  def build_message_key(chat, sender, msg_id, own_users \\ []) when is_binary(msg_id) do
    {:ok, chat_jid} = to_jid(chat)
    chat_str = JID.to_string(chat_jid)

    base = %WACommon.MessageKey{
      fromMe: from_me?(sender, own_users),
      ID: msg_id,
      remoteJID: chat_str
    }

    case sender do
      %JID{user: u, server: _} = peer when u != "" ->
        if from_me?(sender, own_users) do
          base
        else
          %WACommon.MessageKey{base | participant: key_participant(chat_jid, peer)}
        end

      _ ->
        base
    end
  end

  # A 1:1 chat names no participant; a group (or other multi-party chat) does.
  defp key_participant(%JID{server: server}, peer) do
    if server in [JID.default_user_server(), JID.hidden_user_server(), JID.messenger_server()],
      do: nil,
      else: JID.to_string(JID.to_non_ad(peer))
  end

  # Go compares the sender against **both** of our own users — the phone number
  # and the LID (`whatsmeow-main/send.go:494`) — so naming yourself explicitly
  # still yields `fromMe: true`. Without the comparison any non-empty sender was
  # "somebody else", and a key built that way points at a message that does not
  # exist; the server takes the stanza and the recipient draws nothing.
  # `own_users` is empty when the caller has no device in hand, which keeps the
  # old behaviour for everything that never names itself.
  defp from_me?(nil, _own), do: true
  defp from_me?(%JID{user: ""}, _own), do: true
  defp from_me?(%JID{server: ""}, _own), do: true
  defp from_me?(%JID{user: user}, own_users), do: user in own_users

  @doc "Our own bare users — phone number and LID — for `build_message_key/4`."
  @spec own_users(Device.t()) :: [String.t()]
  def own_users(%Device{} = device) do
    [device.jid, device.lid]
    |> Enum.flat_map(fn
      jid when is_binary(jid) and jid != "" ->
        case JID.parse(jid) do
          {:ok, %JID{user: user}} when user != "" -> [user]
          _ -> []
        end

      _ ->
        []
    end)
  end

  @doc """
  Build a `PEER_DATA_OPERATION_REQUEST_MESSAGE` asking the user's
  primary phone to re-forward a message our companion device failed
  to decrypt or never received.

  Used when a `<message>` arrives whose `<enc>` body we can't decrypt
  (`:mac_mismatch`, `:no_session`), the peer is encrypting against a
  stale session, AND the count=1 retry receipt didn't unblock them.
  Mirrors Go's `Client.BuildUnavailableMessageRequest`
  (`whatsmeow-main/send.go:544`). The built message must be sent via
  `send_peer_message/2` (NOT `send_text/3`) — peer messages have
  different routing on the wire (`<message category="peer">`).

  `chat_jid` and `sender_jid` come from the failed inbound's
  `MessageInfo`. For a 1:1 chat both are the peer's JID; for a group
  message `chat_jid` is the group JID and `sender_jid` is the actual
  member.

  Returns a `%WAWebProtobufsE2E.Message{}` ready to feed through
  `send_peer_message/2`.
  """
  @spec build_unavailable_message_request(JID.t() | String.t(), JID.t() | nil, String.t()) ::
          WAWebProtobufsE2E.Message.t()
  def build_unavailable_message_request(chat, sender, msg_id) when is_binary(msg_id) do
    %WAWebProtobufsE2E.Message{
      protocolMessage: %WAWebProtobufsE2E.ProtocolMessage{
        type: :PEER_DATA_OPERATION_REQUEST_MESSAGE,
        peerDataOperationRequestMessage: %WAWebProtobufsE2E.PeerDataOperationRequestMessage{
          peerDataOperationRequestType: :PLACEHOLDER_MESSAGE_RESEND,
          placeholderMessageResendRequest: [
            %WAWebProtobufsE2E.PeerDataOperationRequestMessage.PlaceholderMessageResendRequest{
              messageKey: build_message_key(chat, sender, msg_id)
            }
          ]
        }
      }
    }
  end

  @doc """
  Send a "peer message" — a message addressed to our own primary
  device (not a third party). Used for app-internal coordination
  signals like `PLACEHOLDER_MESSAGE_RESEND` (ask the primary phone
  to re-forward a message), `HISTORY_SYNC_ON_DEMAND` (request more
  history backfill), and similar Peer-Data-Operation requests.

  The outer `<message>` node carries `category="peer"` which tells
  WhatsApp's server to route the stanza to our own JID (NOT to a
  remote peer). The body is still Signal-encrypted, but only
  encrypted for our OWN linked devices and primary — never for a
  third-party recipient. Mirrors Go's `Client.SendPeerMessage`
  (`whatsmeow-main/send.go:468`).

  Returns `{:ok, message_id}` so callers can correlate the
  `PeerDataOperationRequestResponseMessage` reply later.
  """
  @spec send_peer_message(pid() | String.t(), WAWebProtobufsE2E.Message.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def send_peer_message(server, %WAWebProtobufsE2E.Message{} = msg, opts \\ []) do
    with {:ok, %Device{} = device} <- Session.get_device(server),
         {:ok, our_ad_jid} <- parse_device_jid(device.jid) do
      to = JID.to_non_ad(our_ad_jid)
      plaintext = msg |> WAWebProtobufsE2E.Message.encode() |> IO.iodata_to_binary()
      msg_id = Keyword.get_lazy(opts, :message_id, fn -> generate_message_id(device.jid) end)

      # Kept for a retry: the phone answers an envelope it cannot open with a retry receipt, and
      # only a fresh session gets the request through (Go has no peer retries, `send.go:395`).
      for key <- peer_cache_keys(to, device), do: RecentCache.put(key, msg_id, plaintext, "peer")

      # Go encrypts to our own LID (`send.go:1078-1083`). For our own number the PN and the LID are
      # separate session records, so encrypting to the PN kept using a session the phone could no
      # longer open, even after a retry had set up a fresh one under the LID.
      with {:ok, envelope, enc_type, _sess} <-
             encrypt_plaintext_for_peer(server, device, own_lid(device) || to, plaintext, opts),
           node = build_peer_message_node(to, msg_id, msg, envelope, enc_type, device),
           :ok <- Session.send_node(server, node) do
        {:ok, msg_id}
      else
        {:error, reason} -> {:error, {:transport, reason}}
      end
    end
  end

  # Go's `preparePeerMessageNode` (`send.go:1052-1104`): ONE envelope, for our primary phone (our
  # own JID, device 0), a `<meta appdata="default"/>` before it, and `push_priority` so the phone
  # wakes for it. This used to fan the payload out to every device of our account under
  # `<participants>`: other linked devices acked it, the phone could not open it, and app-state key
  # requests, on-demand history and placeholder resends all went unanswered.
  @doc false
  @spec build_peer_message_node(
          JID.t(),
          String.t(),
          WAWebProtobufsE2E.Message.t() | nil,
          binary(),
          String.t(),
          Device.t()
        ) ::
          Node.t()
  def build_peer_message_node(%JID{} = to, msg_id, msg, envelope, enc_type, device) do
    attrs =
      %{"id" => msg_id, "type" => "text", "category" => "peer", "to" => to}
      |> Map.merge(peer_priority(msg))

    identity = if enc_type == "pkmsg", do: [device_identity_node(device)], else: []

    Node.new(
      "message",
      attrs,
      [
        Node.new("meta", %{"appdata" => "default"}, nil),
        Node.new("enc", %{"v" => "2", "type" => enc_type}, envelope)
      ] ++ identity
    )
  end

  defp peer_priority(%WAWebProtobufsE2E.Message{
         protocolMessage: %{type: :APP_STATE_SYNC_KEY_REQUEST}
       }),
       do: %{"push_priority" => "high"}

  defp peer_priority(%WAWebProtobufsE2E.Message{
         protocolMessage: %{
           peerDataOperationRequestMessage: %{peerDataOperationRequestType: :HISTORY_SYNC_ON_DEMAND}
         }
       }),
       do: %{"push_priority" => "high_force", "privacy_sensitive" => "1"}

  defp peer_priority(_msg), do: %{}

  defp own_lid(%Device{lid: lid}) when is_binary(lid) and lid != "" do
    case JID.parse(lid) do
      {:ok, l} -> JID.to_non_ad(l)
      _ -> nil
    end
  end

  defp own_lid(_device), do: nil

  # The retry comes from our phone's PN or LID; file the message under both.
  defp peer_cache_keys(%JID{} = to, %Device{lid: lid}) do
    lid_keys =
      case lid && JID.parse(lid) do
        {:ok, l} -> [Address.session_key(JID.to_non_ad(l))]
        _ -> []
      end

    Enum.uniq([Address.session_key(to) | lid_keys])
  end

  @doc """
  Build a message that, when sent, deletes (revokes) the previously-sent
  message identified by `msg_id`.

  To revoke our own message: pass `nil` (or empty `%JID{}`) as `sender`.
  To revoke another participant's message as a group admin: pass their JID.

  Mirrors Go's `Client.BuildRevoke` (`send.go:513`).
  """
  @spec build_revoke(JID.t() | String.t(), JID.t() | nil, String.t()) ::
          WAWebProtobufsE2E.Message.t()
  def build_revoke(chat, sender, msg_id) when is_binary(msg_id) do
    %WAWebProtobufsE2E.Message{
      protocolMessage: %WAWebProtobufsE2E.ProtocolMessage{
        type: :REVOKE,
        key: build_message_key(chat, sender, msg_id)
      }
    }
  end

  @doc """
  Build a reaction message (emoji reply) targeting a previous message.

  Pass `reaction: ""` to remove a prior reaction.

  Mirrors Go's `Client.BuildReaction` (`send.go:528`).
  """
  @spec build_reaction(JID.t() | String.t(), JID.t() | nil, String.t(), String.t(), [String.t()]) ::
          WAWebProtobufsE2E.Message.t()
  # arch: documented by the `@doc` above — `own_users` only widened the arity.
  def build_reaction(chat, sender, msg_id, reaction, own_users \\ [])
      when is_binary(msg_id) and is_binary(reaction) do
    %WAWebProtobufsE2E.Message{
      reactionMessage: %WAWebProtobufsE2E.ReactionMessage{
        key: build_message_key(chat, sender, msg_id, own_users),
        text: reaction,
        senderTimestampMS: System.system_time(:millisecond)
      }
    }
  end

  @doc """
  Build an edit message that replaces the body of the previously-sent
  message `msg_id` with `new_content`.

  `new_content` should be a `%WAWebProtobufsE2E.Message{}` (e.g.
  `%WAWebProtobufsE2E.Message{conversation: "edited body"}`).

  WhatsApp enforces a 20-minute edit window — outside that, the server
  silently drops the edit. Mirrors Go's `Client.BuildEdit` and
  `whatsmeow.EditWindow` (`send.go:585+`).
  """
  @spec build_edit(JID.t() | String.t(), String.t(), WAWebProtobufsE2E.Message.t()) ::
          WAWebProtobufsE2E.Message.t()
  def build_edit(chat, msg_id, %WAWebProtobufsE2E.Message{} = new_content)
      when is_binary(msg_id) do
    %WAWebProtobufsE2E.Message{
      editedMessage: %WAWebProtobufsE2E.FutureProofMessage{
        message: %WAWebProtobufsE2E.Message{
          protocolMessage: %WAWebProtobufsE2E.ProtocolMessage{
            type: :MESSAGE_EDIT,
            key: build_message_key(chat, nil, msg_id),
            editedMessage: new_content,
            timestampMS: System.system_time(:millisecond)
          }
        }
      }
    }
  end

  @doc """
  Build a poll creation message.

  `selectable_count` clamps how many options a voter can pick at once.
  Pass `1` for single-select, `0` to disable the limit.

  Mirrors Go's `Client.BuildPollCreation` (`msgsecret.go:326`). The poll
  vote builder lives in `Whatsmeow.MsgSecret` because votes are encrypted
  via the message-secret HKDF derivation.
  """
  @spec build_poll_creation(String.t(), [String.t()], non_neg_integer()) ::
          WAWebProtobufsE2E.Message.t()
  def build_poll_creation(name, option_names, selectable_count)
      when is_binary(name) and is_list(option_names) and is_integer(selectable_count) and
             selectable_count >= 0 do
    msg_secret = :crypto.strong_rand_bytes(32)

    selectable =
      if selectable_count > length(option_names), do: 0, else: selectable_count

    options =
      Enum.map(option_names, fn opt when is_binary(opt) ->
        %WAWebProtobufsE2E.PollCreationMessage.Option{optionName: opt}
      end)

    %WAWebProtobufsE2E.Message{
      pollCreationMessage: %WAWebProtobufsE2E.PollCreationMessage{
        name: name,
        options: options,
        selectableOptionsCount: selectable
      },
      messageContextInfo: %WAWebProtobufsE2E.MessageContextInfo{
        messageSecret: msg_secret
      }
    }
  end

  # --- outbound media -----------------------------------------------------

  @doc """
  Send an image to `peer`. Encrypts the bytes for media upload, uploads
  to the WhatsApp CDN, then sends a Signal-encrypted `<message>`
  carrying the resulting `imageMessage` descriptor.

  Required: a `:media_conn` opt (fetch via `Whatsmeow.Media.Refresh.refresh/2`).

  Optional:
    * `:caption` — image caption.
    * `:mime_type` — defaults to `"image/jpeg"`.
    * `:decorate` — a `fun(message) -> message` applied to the built payload
      before encryption. This is how media gets a `contextInfo`, which is the
      only way to send it as a reply, with mentions, view-once, or as an album
      item — the payload does not exist until after the upload, so there is
      nothing to compose with beforehand:

          Send.send_image(session, peer, bytes,
            media_conn: conn,
            decorate: &Whatsmeow.Content.reply(&1, quoted_key, quoted))

  Returns `{:ok, message_id}` like `send_text/3`.
  """
  @spec send_image(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_image(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :image, opts)
  end

  @doc "Send a video to `peer`. Same options as `send_image/4`."
  @spec send_video(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_video(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :video, opts)
  end

  @doc "Send an audio file (music/podcast) to `peer`."
  @spec send_audio(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_audio(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :audio, opts)
  end

  @doc "Send a voice note (PTT-flagged audio) to `peer`."
  @spec send_voice(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_voice(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :voice, opts)
  end

  @doc "Send a document to `peer`. Pass `:file_name` and `:mime_type` opts."
  @spec send_document(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_document(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :document, opts)
  end

  @doc """
  Send a sticker to `peer`.

  `bytes` must be a WebP image — WhatsApp rejects anything else, and an animated
  sticker must be animated WebP with `animated: true`. 512×512 is the standard
  size.
  """
  @spec send_sticker(pid() | String.t(), JID.t() | String.t(), binary(), keyword()) ::
          {:ok, message_id :: String.t()} | {:error, term()}
  def send_sticker(server, peer, bytes, opts \\ []) when is_binary(bytes) do
    send_media(server, peer, bytes, :sticker, opts)
  end

  defp send_media(server, peer, bytes, kind, opts) do
    with {:ok, peer_jid} <- to_jid(peer),
         {:ok, upload} <- upload_media_bytes(bytes, kind, opts) do
      inner_proto =
        kind
        |> build_media_message_proto(upload, opts)
        |> decorate(opts)

      # `message_type/1` gives "text" for media, as Go's `sendDM` does: the
      # payload kind lives in the protobuf, not the stanza. `"media"` was a
      # silent delivery killer (accepted, never rendered). Groups route too.
      send_message(server, peer_jid, inner_proto, opts)
    end
  end

  # The `:decorate` hook: a 1-arity function applied to the built media message
  # before it is encrypted.
  #
  # Media has to be uploaded before its payload can exist, so — unlike text —
  # there is no message to hand to `Whatsmeow.Content.reply/3` beforehand. Without
  # this hook you simply cannot send an image as a reply, a video with mentions,
  # view-once media, or an album item: every one of those is a `contextInfo` on a
  # payload only this function ever holds.
  defp decorate(%WAWebProtobufsE2E.Message{} = msg, opts) do
    case Keyword.get(opts, :decorate) do
      fun when is_function(fun, 1) ->
        case fun.(msg) do
          %WAWebProtobufsE2E.Message{} = decorated -> decorated
          _ -> msg
        end

      _ ->
        msg
    end
  end

  defp upload_media_bytes(bytes, kind, opts) do
    media_conn = Keyword.get(opts, :media_conn)

    if is_nil(media_conn) do
      {:error, :media_conn_required}
    else
      # Audio/voice share encryption keys; the CDN distinguishes them
      # by mms-type but the HKDF info is the same string.
      crypto_kind = if kind == :voice, do: :audio, else: kind

      case Upload.upload(bytes, crypto_kind, media_conn: media_conn) do
        {:ok, upload} -> {:ok, upload}
        {:error, _} = err -> err
      end
    end
  end

  # Build the unencoded `%WAWebProtobufsE2E.Message{}` carrying a media
  # descriptor. Returns the struct (NOT the encoded bytes) so the caller
  # can rewrap it inside a `DeviceSentMessage` for own-device fanout
  # before encoding per-device plaintexts.
  #
  # For image/video, `:jpeg_thumbnail` (+ `:width`/`:height`) carry the inline
  # preview WhatsApp shows before download. WITHOUT a thumbnail the recipient
  # sees a grey placeholder until they manually tap-to-download — the full
  # media (URL/mediaKey/sha) is correct, only the preview is missing. The
  # caller is responsible for generating the thumbnail (e.g. via ImageMagick).
  @doc false
  def build_media_message_proto(:image, upload, opts) do
    %WAWebProtobufsE2E.Message{
      imageMessage: %WAWebProtobufsE2E.ImageMessage{
        URL: upload.url,
        directPath: upload.direct_path,
        mediaKey: upload.media_key,
        fileSHA256: upload.file_sha256,
        fileEncSHA256: upload.file_enc_sha256,
        fileLength: upload.file_length,
        mimetype: Keyword.get(opts, :mime_type, "image/jpeg"),
        caption: Keyword.get(opts, :caption),
        mediaKeyTimestamp: System.os_time(:second),
        JPEGThumbnail: Keyword.get(opts, :jpeg_thumbnail),
        height: Keyword.get(opts, :height),
        width: Keyword.get(opts, :width)
      }
    }
  end

  def build_media_message_proto(:video, upload, opts) do
    %WAWebProtobufsE2E.Message{
      videoMessage: %WAWebProtobufsE2E.VideoMessage{
        URL: upload.url,
        directPath: upload.direct_path,
        mediaKey: upload.media_key,
        fileSHA256: upload.file_sha256,
        fileEncSHA256: upload.file_enc_sha256,
        fileLength: upload.file_length,
        mimetype: Keyword.get(opts, :mime_type, "video/mp4"),
        caption: Keyword.get(opts, :caption),
        seconds: Keyword.get(opts, :duration_seconds),
        mediaKeyTimestamp: System.os_time(:second),
        JPEGThumbnail: Keyword.get(opts, :jpeg_thumbnail),
        height: Keyword.get(opts, :height),
        width: Keyword.get(opts, :width)
      }
    }
  end

  def build_media_message_proto(kind, upload, opts) when kind in [:audio, :voice] do
    %WAWebProtobufsE2E.Message{
      audioMessage: %WAWebProtobufsE2E.AudioMessage{
        URL: upload.url,
        directPath: upload.direct_path,
        mediaKey: upload.media_key,
        fileSHA256: upload.file_sha256,
        fileEncSHA256: upload.file_enc_sha256,
        fileLength: upload.file_length,
        mimetype: Keyword.get(opts, :mime_type, "audio/ogg; codecs=opus"),
        seconds: Keyword.get(opts, :duration_seconds),
        PTT: kind == :voice,
        # The bars on the bubble. WhatsApp draws them from these bytes and
        # nothing else: without the field a voice note renders as a flat line,
        # which reads as a broken recording before anybody presses play.
        # 64 bytes, each an amplitude 0..100 — the caller measures them, since
        # only the caller has the audio before it was encrypted.
        waveform: Keyword.get(opts, :waveform),
        mediaKeyTimestamp: System.os_time(:second)
      }
    }
  end

  def build_media_message_proto(:sticker, upload, opts) do
    %WAWebProtobufsE2E.Message{
      stickerMessage: %WAWebProtobufsE2E.StickerMessage{
        URL: upload.url,
        directPath: upload.direct_path,
        mediaKey: upload.media_key,
        fileEncSHA256: upload.file_enc_sha256,
        fileSHA256: upload.file_sha256,
        fileLength: upload.file_length,
        # Stickers are WebP by definition; the server rejects other types.
        mimetype: Keyword.get(opts, :mime_type, "image/webp"),
        width: Keyword.get(opts, :width, 512),
        height: Keyword.get(opts, :height, 512),
        isAnimated: Keyword.get(opts, :animated, false),
        mediaKeyTimestamp: System.os_time(:second)
      }
    }
  end

  def build_media_message_proto(:document, upload, opts) do
    %WAWebProtobufsE2E.Message{
      documentMessage: %WAWebProtobufsE2E.DocumentMessage{
        URL: upload.url,
        directPath: upload.direct_path,
        mediaKey: upload.media_key,
        fileSHA256: upload.file_sha256,
        fileEncSHA256: upload.file_enc_sha256,
        fileLength: upload.file_length,
        mimetype: Keyword.get(opts, :mime_type, "application/octet-stream"),
        fileName: Keyword.get(opts, :file_name),
        caption: Keyword.get(opts, :caption),
        mediaKeyTimestamp: System.os_time(:second)
      }
    }
  end

  @doc """
  Encrypt arbitrary plaintext (already-marshalled `WaE2E.Message` bytes)
  for a single peer device. Returns `{:ok, envelope, enc_type, new_session}`
  where `enc_type` is `"msg"` (steady state) or `"pkmsg"` (first contact,
  X3DH bootstrap).

  Public so callers building a fanout (e.g. group SKDM distribution) can
  reuse the steady-state / first-contact selection logic without rewriting
  bundle fetching + identity stashing.

  ## Persistence is part of this call

  The advanced session is written to the store *before* returning, inside the
  same `Whatsmeow.Signal.Lock` critical section that read it. Callers must not
  persist the returned session again — a second write outside the lock would
  re-open the very race the lock closes, clobbering whatever the receive path
  stored in the meantime. The session comes back in the tuple for inspection and
  tests, not as a to-do.

  Persisting before the wire write (rather than after) is deliberate: if the
  write fails we have advanced our sending chain and lost one message, which the
  peer absorbs as a skipped message key. The alternative — reusing a chain key
  after a failed send — repeats a message key, and that is a nonce reuse, not a
  lost message.
  """
  @spec encrypt_plaintext_for_peer(
          pid() | String.t(),
          Device.t(),
          JID.t(),
          binary(),
          keyword()
        ) ::
          {:ok, envelope :: binary(), enc_type :: String.t(), new_session :: term()}
          | {:error, send_error()}
  def encrypt_plaintext_for_peer(server, %Device{} = device, %JID{} = peer, plaintext, opts) do
    # The session is filed under the peer's encryption identity (LID where one
    # is known), never under the address we happen to be sending to. `peer`
    # stays the wire address and stays the address we fetch a prekey bundle
    # from below — upstream Go draws the same line, keeping
    # `sessionAddressToJID` so the bundle IQ goes to the original JID while the
    # session lives under `encryptionIdentity` (`whatsmeow-main/send.go:1285-1312`).
    #
    # Resolved here, before `Lock.with_session` below, so the lookup stays out
    # of the critical section and both writers to this device — an inbound
    # decrypt and this encrypt — compute the same lock key.
    their_id = Address.session_key(peer)
    their_id_pub_override = Keyword.get(opts, :their_identity_pub)

    # Steady state runs under the per-session lock: load, encrypt, and store are
    # one atomic step against a concurrent decrypt of the same record. The
    # first-contact branch deliberately runs *outside* it — X3DH needs a
    # prekey-bundle IQ, and waiting on the network while holding a database
    # transaction would pin a pool connection per fanout worker. There is no
    # read-modify-write to protect there anyway: the session is created, not
    # mutated.
    # `:force_new_session` skips the load entirely, so the branch below runs
    # X3DH and a fresh ratchet replaces the wedged one. That is the whole
    # answer to a retry receipt: the peer is telling us its half of this
    # session cannot open our envelopes, and re-encrypting under the same
    # session produces another envelope it cannot open. Nothing is deleted —
    # the new session is persisted over the old one by the same write the
    # first-contact path already does.
    locked =
      if Keyword.get(opts, :force_new_session, false) do
        :no_session
      else
        Lock.with_session(device.jid, their_id, fn ->
          encrypt_if_session(device, their_id, their_id_pub_override, plaintext)
        end)
      end

    case locked do
      :no_session ->
        timeout = Keyword.get(opts, :bundle_timeout, 5_000)

        # **A device that had no bundle a minute ago still has none.**
        #
        # Asked here rather than inside `fetch_prekey_bundle/3` so the skip is
        # free: no IQ, no thirty-second wait, no log line per message. The
        # session lookup above still runs, which is correct — it is local, and a
        # companion that came back via an inbound `pkmsg` has a session now and
        # never reaches this branch at all.
        if DeviceCache.no_bundle?(peer) do
          {:error, :no_bundle}
        else
          # The batch above answered for this device, or it did not. Both are
          # ordinary: `nil` simply means ask, which is what always happened.
          opts
          |> Keyword.get(:bundles, %{})
          |> Map.get(bundle_key(peer))
          |> encrypt_with_prefetched(server, device, peer, their_id, plaintext, timeout)
        end

      result ->
        result
    end
  end

  defp encrypt_with_prefetched(
         %PreKeyBundle{} = bundle,
         _server,
         device,
         _peer,
         their_id,
         plaintext,
         _timeout
       ),
       do: encrypt_with_bundle(device, their_id, plaintext, bundle)

  defp encrypt_with_prefetched(
         {:error, :no_bundle},
         _server,
         _device,
         peer,
         _their_id,
         _plaintext,
         _timeout
       ) do
    DeviceCache.note_no_bundle(peer)
    {:error, :no_bundle}
  end

  defp encrypt_with_prefetched(
         {:error, reason},
         _server,
         _device,
         _peer,
         _their_id,
         _plaintext,
         _timeout
       ),
       do: {:error, {:bundle_error, reason}}

  defp encrypt_with_prefetched(nil, server, device, peer, their_id, plaintext, timeout),
    do: fetch_and_encrypt(server, device, peer, their_id, plaintext, timeout)

  defp fetch_and_encrypt(server, %Device{} = device, %JID{} = peer, their_id, plaintext, timeout) do
    case fetch_prekey_bundle(server, peer, timeout) do
      {:ok, bundle} ->
        encrypt_with_bundle(device, their_id, plaintext, bundle)

      # **Only this exact answer is remembered.**
      #
      # `:no_bundle` means the server completed the round-trip and declined to
      # name the device — the signature of a companion nobody can address any
      # more. A timeout or a transport error says nothing about the device and
      # must not be cached, or one bad minute silences a live phone for fifteen.
      {:error, :no_bundle} = err ->
        DeviceCache.note_no_bundle(peer)
        err

      {:error, _} = err ->
        err
    end
  end

  # X3DH against a bundle, however it arrived — the batch above or the
  # per-device fetch. Extracted so the two cannot drift: the identity stash and
  # the session write are not optional extras, and a second copy of this is a
  # second place to forget one of them.
  defp encrypt_with_bundle(%Device{} = device, their_id, plaintext, bundle) do
    case WireEncrypt.encrypt_prekey_envelope(
           plaintext,
           device.identity_key,
           device.registration_id,
           bundle
         ) do
      {:ok, envelope, sess} ->
        _ = Decrypt.stash_identity_pub(device.jid, their_id, bundle.identity_pub)

        # Take the lock for the write alone. The bundle fetch had to stay
        # outside it; the store itself must not.
        _ =
          Lock.with_session(device.jid, their_id, fn ->
            Decrypt.persist_session(device.jid, their_id, sess)
          end)

        {:ok, envelope, "pkmsg", sess}

      {:error, reason} ->
        {:error, {:encrypt, reason}}
    end
  end

  # Inside the session lock: encrypt on the stored session, or `:no_session`.
  defp encrypt_if_session(device, their_id, their_id_pub_override, plaintext) do
    case load_session_and_identity(device.jid, their_id, their_id_pub_override) do
      {:ok, sess, their_id_pub} ->
        encrypt_with_existing_session(device, their_id, sess, their_id_pub, plaintext)

      :no_session ->
        :no_session
    end
  end

  # The steady-state encrypt, running inside the session lock. Everything here is
  # CPU + two local database round-trips; nothing waits on the network.
  defp encrypt_with_existing_session(%Device{} = device, their_id, sess, their_id_pub, plaintext) do
    our_id_pub = Curve25519.public_for(device.identity_key)

    case WireEncrypt.encrypt_signal_envelope(plaintext, sess, our_id_pub, their_id_pub) do
      {:ok, inner_envelope, new_sess} ->
        # The advanced chain has to be durable *before* the envelope leaves.
        # Sending on a chain we failed to store means the next encrypt reloads
        # the old session and reuses chain key N for a second, different
        # message — a nonce reuse, and the peer drops everything after it.
        # Losing this one message is the cheaper failure and the only one the
        # caller can see and retry. The write used to be discarded with `_ =`,
        # so a database blip degraded silently into a wedged session.
        #
        # `:no_store` is the documented no-Repo mode and stays non-fatal:
        # nothing was meant to be persisted, so nothing was lost.
        with :ok <- persisted(device.jid, their_id, new_sess) do
          wrap_envelope(Map.get(sess, :pending_pre_key), inner_envelope, new_sess)
        end

      {:error, reason} ->
        {:error, {:encrypt, reason}}
    end
  end

  # Until the peer has acked ANY of our messages we MUST keep
  # shipping `PreKeySignalMessage`s — the peer has no Signal
  # session for us yet, so a bare `<enc type="msg">` would be
  # silently dropped and the chat UI would stick on "Waiting
  # for this message" forever. libsignal-java mirrors this via
  # `SessionState.hasPendingPreKey()` — we mirror via
  # `Session.pending_pre_key` on `%Whatsmeow.Signal.Session{}`.
  #
  # `Map.get/2` (not dot-access, at the call site) so legacy persisted Session
  # structs that predate this field don't crash the encrypt
  # path with `KeyError`. Missing == treated as `nil` ==
  # steady-state `msg` — which is the right default for a
  # session that has already exchanged messages.
  defp wrap_envelope(%{} = pending, inner_envelope, new_sess),
    do: {:ok, WireEncrypt.wrap_as_pkmsg(inner_envelope, pending), "pkmsg", new_sess}

  defp wrap_envelope(_no_pending, inner_envelope, new_sess),
    do: {:ok, inner_envelope, "msg", new_sess}

  defp persisted(our_jid, their_id, sess) do
    case Decrypt.persist_session(our_jid, their_id, sess) do
      :ok ->
        :ok

      {:error, :no_store} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[whatsmeow] refusing to send: could not persist the advanced session for " <>
            "#{their_id}: #{inspect(reason)}"
        )

        {:error, {:persist_session, reason}}
    end
  end

  # --- Parallel fanout helpers --------------------------------------------
  #
  # Encrypt-per-device is independent work, but historically ran serially
  # via Enum.reduce — a group of 50 participants meant 50 sequential
  # X3DH / SKDM encryptions plus 50 PreKey-bundle IQ round-trips when no
  # session existed. `parallel_fanout/2` runs the per-device encrypt
  # closure under `Task.async_stream/3` with `Whatsmeow.Config.send_concurrency/0`
  # workers (default 8 — see Config docs) and collects
  # `{participant_nodes, any_pkmsg?}`. Order of `participant_nodes` is irrelevant
  # on the wire (the server doesn't depend on participant order inside
  # `<participants>`), so we use `ordered: false`.
  #
  # No session accumulator: each worker persists its own advanced session inside
  # the lock it encrypted under (see `encrypt_plaintext_for_peer/5`). Batching the
  # writes until after the send is what let a concurrent decrypt get clobbered.

  @doc "Encrypt one envelope per recipient device in parallel, returning the `<to>` nodes and whether any used `pkmsg`."
  @spec parallel_fanout(
          [JID.t()],
          (JID.t() ->
             {JID.t(), {:ok, binary(), String.t(), term()} | {:error, term()}}),
          %{optional(String.t()) => String.t()}
        ) :: {[Node.t()], boolean()}
  def parallel_fanout(devices, encrypt_fun, enc_attrs \\ %{})
      when is_list(devices) and is_function(encrypt_fun, 1) and is_map(enc_attrs) do
    devices
    |> Task.async_stream(encrypt_fun,
      max_concurrency: Whatsmeow.Config.send_concurrency(),
      ordered: false,
      timeout: Whatsmeow.Config.fanout_task_timeout_ms(),
      on_timeout: :kill_task
    )
    |> Enum.reduce({[], false}, &collect_fanout_result(&1, &2, enc_attrs))
  end

  defp collect_fanout_result(
         {:ok, {%JID{} = ad_jid, {:ok, envelope, enc_type, _new_sess}}},
         {nodes, pkmsg?},
         enc_attrs
       )
       when enc_type in ["msg", "pkmsg"] do
    participant = build_participant_node(ad_jid, envelope, enc_type, enc_attrs)
    {[participant | nodes], pkmsg? or enc_type == "pkmsg"}
  end

  defp collect_fanout_result({:ok, {%JID{} = ad_jid, {:error, reason}}}, acc, _enc_attrs) do
    Logger.warning("[whatsmeow] dm fanout: skipped #{JID.to_string(ad_jid)}: #{inspect(reason)}")

    acc
  end

  defp collect_fanout_result({:exit, reason}, acc, _enc_attrs) do
    Logger.warning("[whatsmeow] dm fanout: task crashed: #{inspect(reason)}")
    acc
  end

  # --- answering a retry receipt ---------------------------------------

  @doc """
  Answer a `<receipt type="retry">` — the peer could not decrypt something.

  ## The failure this closes

  `whatsmeow_ex` *sends* retry receipts when it cannot decrypt an inbound
  message, and did nothing at all when it received one. So a recipient whose
  Signal session had diverged sat on **"في انتظار هذه الرسالة"** forever,
  while the sender held a delivery receipt and every screen said the message
  had landed.

  Measured on a live install: one reply, three of the recipient's devices.
  The laptop opened it and read it. The phone asked for a retry twice, was
  never answered, and the person never saw a word of it.

  ## Why re-sending the same message does not work

  It was tried, in the application above this library, and removed: encryption
  is per device, so an ordinary re-send fans out to every device and
  re-encrypts under the *same* wedged session. The laptop showed the sentence
  three times and the phone still could not read any of them.

  So this does the two things that actually matter, which an ordinary send
  cannot do:

    * `force_new_session: true` — the peer is telling us its half of this
      session cannot open our envelopes. A fresh X3DH exchange replaces the
      ratchet; re-encrypting under the old one produces another envelope it
      cannot open.
    * **one device**, the one that asked. Every other device already read it.

  Mirrors Go's `handleRetryReceipt` (`whatsmeow-main/retry.go`).
  """
  def answer_retry(server, %Device{} = device, device_id, %JID{} = from, msg_id, meta \\ %{}) do
    with :not_found <- RecentCache.get(Address.session_key(JID.to_non_ad(from)), msg_id),
         :not_found <- RecentCache.get_by_id(msg_id) do
      Logger.warning(
        "[whatsmeow] retry receipt for an unknown or expired message id=#{msg_id}",
        device_id: device_id
      )

      {:error, :unknown_message}
    else
      {:ok, %{to_jid: peer, plaintext: plaintext, msg_type: msg_type}} ->
        peer_jid = parse_peer(peer, from)
        plaintext = retry_payload(device, from, peer_jid, plaintext, msg_type)
        resend_to_device(server, device, from, peer_jid, plaintext, msg_type, msg_id, meta)
    end
  end

  # Go's `handleRetryReceipt` (`retry.go:266-277`): when one of OUR devices asks, it gets the copy
  # our devices get, a `DeviceSentMessage` naming the chat, not the bare message the peer got.
  # A peer message is already addressed to us and is sent as it is.
  @doc false
  @spec retry_payload(Device.t(), JID.t(), JID.t(), binary(), String.t()) :: binary()
  def retry_payload(%Device{} = device, %JID{} = from, %JID{} = chat, plaintext, msg_type)
      when msg_type != "peer" do
    if own_user?(device, from) and not own_user?(device, chat) do
      %WAWebProtobufsE2E.Message{
        deviceSentMessage: %WAWebProtobufsE2E.DeviceSentMessage{
          destinationJID: JID.to_string(chat),
          message: decoded(plaintext)
        }
      }
      |> WAWebProtobufsE2E.Message.encode()
      |> IO.iodata_to_binary()
    else
      plaintext
    end
  end

  def retry_payload(_device, _from, _chat, plaintext, _msg_type), do: plaintext

  defp own_user?(%Device{jid: jid, lid: lid}, %JID{user: user}) do
    Enum.any?([jid, lid], fn own ->
      case is_binary(own) && JID.parse(own) do
        {:ok, %JID{user: ^user}} -> true
        _ -> false
      end
    end)
  end

  # The cache stores the JID as a string; everything downstream wants a
  # struct. Falls back to the retrying device's own bare JID, which is the
  # same conversation by definition.
  defp parse_peer(peer, %JID{} = from) do
    case JID.parse(peer) do
      {:ok, %JID{} = jid} -> jid
      _ -> %{from | device: nil, agent: nil}
    end
  rescue
    _ -> from
  end

  # A retry receipt hands us the cached **plaintext**, not the struct it came
  # from, and the `<biz>` / `<meta polltype>` children are derived from the
  # struct. Decoding it back costs a microsecond and keeps a re-sent buttons or
  # poll message the same shape as the first attempt; anything that will not
  # decode is re-sent exactly as before.
  defp decoded(plaintext) when is_binary(plaintext) do
    WAWebProtobufsE2E.Message.decode(plaintext)
  rescue
    # arch: this only decides whether two optional children are attached; a
    # malformed cache entry must not fail the retry it is there to answer.
    _ -> nil
  end

  # Go's retry reply (`retry.go:366-397`) is not a normal send: `to` is the device that asked,
  # `recipient` the chat when that device is ours, `device_fanout="false"`, and ONE `<enc count>`.
  # Reusing the send shape (`to` = chat, `<participants>`) got a 400 for our own phone's retry.
  @doc false
  @spec build_retry_message_node(
          JID.t(),
          JID.t(),
          String.t(),
          binary(),
          String.t(),
          Device.t(),
          String.t(),
          term(),
          map()
        ) ::
          Node.t()
  # `meta` is the receipt's `<retry t count>` and `recipient`: Go sends the ORIGINAL message's `t`
  # and the real attempt (`retry.go:212-216`). Live, a reply stamped with the current time was
  # accepted and never delivered: the server matches the resend to the original by it.
  def build_retry_message_node(
        %JID{} = asker,
        %JID{} = chat,
        msg_id,
        envelope,
        enc_type,
        device,
        msg_type,
        message,
        meta \\ %{}
      ) do
    attrs =
      %{
        "to" => asker,
        "type" => msg_type,
        "id" => msg_id,
        "t" => meta[:t] || Integer.to_string(System.os_time(:second)),
        "device_fanout" => "false"
      }
      |> then(fn a ->
        cond do
          meta[:recipient] ->
            Map.put(a, "recipient", meta[:recipient])

          own_user?(device, asker) and not own_user?(device, chat) ->
            Map.put(a, "recipient", JID.to_non_ad(chat))

          true ->
            a
        end
      end)

    enc =
      Node.new("enc", %{"v" => "2", "type" => enc_type, "count" => meta[:count] || "1"}, envelope)

    identity = if enc_type == "pkmsg", do: [device_identity_node(device)], else: []

    Node.new("message", attrs, [enc | identity] ++ declaration_nodes(msg_type, message))
  end

  defp resend_to_device(server, device, from, peer_jid, plaintext, msg_type, msg_id, meta) do
    Logger.info(
      "[whatsmeow] answering a retry receipt id=#{msg_id} device=#{JID.to_string(from)}",
      device_id: device.jid
    )

    # A fresh session needs the device's prekey bundle; the server took 5-14 s to hand over our own
    # phone's, past the 5 s default. Go waits on its ordinary IQ timeout.
    case encrypt_plaintext_for_peer(server, device, from, plaintext,
           force_new_session: true,
           bundle_timeout: 30_000
         ) do
      {:ok, envelope, enc_type, _sess} when msg_type == "peer" ->
        node =
          build_peer_message_node(
            JID.to_non_ad(from),
            msg_id,
            decoded(plaintext),
            envelope,
            enc_type,
            device
          )

        Session.send_node(server, node)

      {:ok, envelope, enc_type, _sess} when peer_jid.server != "g.us" ->
        node =
          build_retry_message_node(
            from,
            peer_jid,
            msg_id,
            envelope,
            enc_type,
            device,
            msg_type,
            decoded(plaintext),
            meta
          )

        Session.send_node(server, node)

      {:ok, envelope, enc_type, _sess} ->
        node =
          build_dm_message_node(
            peer_jid,
            msg_id,
            [build_participant_node(from, envelope, enc_type)],
            device,
            enc_type == "pkmsg",
            msg_type,
            decoded(plaintext)
          )

        Session.send_node(server, attach_tctoken(node, device.jid, peer_jid))

      other ->
        Logger.warning("[whatsmeow] could not re-encrypt for a retry: #{inspect(other)}",
          device_id: device.jid
        )

        {:error, other}
    end
  end
end
