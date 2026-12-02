defmodule Whatsmeow.Send.Group do
  @moduledoc """
  Outbound group message pipeline (`<enc type="skmsg">` + SKDM fanout).

  This is the symmetric counterpart of `Whatsmeow.Signal.GroupDecrypt` —
  the cipher state machine already exists; this module handles the
  framing + fanout to every participant device.

  ## Pipeline

      caller plaintext
            │
            │ build WaE2E.Message{conversation: text}, marshal
            ▼
   ┌───────────────────────────────────────────────────────────────┐
   │ Load or create a %GroupSession{} for (our_jid, group_jid).    │
   │ On miss → `GroupSession.new/1` mints a fresh signing keypair  │
   │ + random chain key + iteration 0.                              │
   └───────────────────────────────────────────────────────────────┘
            │
            ├──────────────► encrypt body with GroupDecrypt.encrypt_envelope
            │                → `<enc v="2" type="skmsg">…</enc>`
            │
            └──────────────► build SKDM bytes (WaE2E.Message wrapper
                              carrying `axolotlSenderKeyDistributionMessage`)
                              and 1:1-encrypt them PER participant device:
                              → `<to jid=AD><enc v="2" type="msg|pkmsg">…</enc></to>`
                                fanned out under a `<participants>` node.

  Sender's own device JID is filtered out — Go's `sendGroup` does the same
  through the `DeviceSentMessage` exclusion. Hosted-server JIDs are filtered
  out (groups don't fan out to hosted).

  ## What this version does NOT do (yet)

  * A group-member cache: every send asks `Whatsmeow.Group.get_group_info/3`
    for the members (one IQ) unless the caller passes `:participants`.
  * The `:send` plugin hook (DM path only).
  * Retry-receipt-driven re-distribution when a peer reports
    `:no_session` — that's the retry-receipt task.
  * Reporting token (`<reporting>`). Optional for production sends; can be
    bolted on later via `MsgSecret` once we wire it.

  Mirrors `whatsmeow-main/send.go#sendGroup` (lines 747–819).
  """

  require Logger

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Group, as: GroupIQ
  alias Whatsmeow.Retry.RecentCache
  alias Whatsmeow.Send
  alias Whatsmeow.Session
  alias Whatsmeow.Signal.GroupDecrypt
  alias Whatsmeow.Signal.GroupSession
  alias Whatsmeow.Signal.Lock
  alias Whatsmeow.Signal.SenderKeyWire
  alias Whatsmeow.Signal.SenderKeyWire.SenderKeyDistributionMessage, as: WireSKDM
  alias Whatsmeow.Signal.Store.Adapter
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID
  alias Whatsmeow.User

  @typedoc "Things that can go wrong on group send."
  @type send_error ::
          :no_device
          | :not_connected
          | :invalid_group_jid
          | :no_participants
          | :no_devices_resolved
          | {:transport, term()}
          | {:fanout, term()}

  @doc """
  Send any `%WAWebProtobufsE2E.Message{}` to a group: text, media, reaction, poll, edit, revoke.

  `group` is the group JID (`%JID{}` or string, server `g.us`). Members come from
  `Whatsmeow.Group.get_group_info/3` (one IQ per send) unless `:participants` is
  given; a LID-addressed group is sent with `addressing_mode="lid"`, as Go does.

  Opts: `:participants` (user JIDs, skips the lookup), `:addressing_mode` (with
  `:participants`), `:message_id`, `:registration_id`, `:bundle_timeout`,
  `:device_timeout`. Returns `{:ok, message_id}`.

  Mirrors `whatsmeow-main/send.go#sendGroup` and `prepareMessageNode`.
  """
  @spec send_message(
          pid() | String.t(),
          JID.t() | String.t(),
          WAWebProtobufsE2E.Message.t(),
          keyword()
        ) ::
          {:ok, String.t()} | {:error, send_error()}
  def send_message(server, group, %WAWebProtobufsE2E.Message{} = message, opts \\ []) do
    with {:ok, group_jid} <- to_group_jid(group),
         {:ok, participants, mode} <- fetch_participants(server, group_jid, opts),
         {:ok, %Device{} = device} <- Session.get_device(server),
         {:ok, devices} <- resolve_devices(server, participants, device, opts) do
      run_send(
        server,
        device,
        group_jid,
        devices,
        message,
        Keyword.put(opts, :addressing_mode, mode)
      )
    end
  end

  @doc "Send `text` to a group. Same opts as `send_message/4`."
  @spec send_text(pid() | String.t(), JID.t() | String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, send_error()}
  def send_text(server, group, text, opts \\ []) when is_binary(text),
    do: send_message(server, group, %WAWebProtobufsE2E.Message{conversation: text}, opts)

  # --- Orchestration ---------------------------------------------------------

  defp run_send(server, %Device{} = device, %JID{} = group_jid, devices, message, opts) do
    group_id_str = JID.to_string(group_jid)
    # `Device.jid` is already a string — it is the schema's primary key. Running
    # it back through `JID.to_string/1`, which only has a `%JID{}` clause, raised
    # FunctionClauseError on every group send. Nothing caught it because the
    # tests for this module stop at input validation and never reach here.
    sender_id = device.jid
    sender_key_id = Keyword.get(opts, :registration_id, device.registration_id || 0)

    body_plaintext = message |> WAWebProtobufsE2E.Message.encode() |> IO.iodata_to_binary()
    msg_type = Send.message_type(message)

    # Load, encrypt, and store the sender key as one atomic step. The fanout
    # below waits on prekey-bundle IQs, so leaving the store until after it (as
    # this used to) left a multi-second window in which a second concurrent group
    # send would load the same chain key and encrypt at the same iteration —
    # repeating a message key, not merely losing an update. Persisting up front
    # means a failed wire write costs one skipped iteration, which every group
    # member's ratchet already knows how to absorb.
    # The SKDM is the chain BEFORE this message (Go creates it first, `send.go:790-808`): built from
    # the advanced chain, it seeded every receiver one step past the text it came with, which they
    # then dropped as a duplicate. Live: our group messages reached the other number with no body.
    {body_envelope, before} =
      Lock.with_sender_key(device.jid, group_id_str, sender_id, fn ->
        {:ok, gs} = load_or_new_group_session(device.jid, group_id_str, sender_id, sender_key_id)
        {envelope, advanced, for_skdm} = seal(gs, body_plaintext)
        _ = persist_group_session(device.jid, group_id_str, sender_id, advanced)
        {envelope, for_skdm}
      end)

    skdm_plaintext = build_skdm_plaintext(group_id_str, before)

    hide = hide_attrs(msg_type, message)

    with {:ok, participant_nodes, include_identity?} <-
           fanout_skdm(server, device, devices, skdm_plaintext, hide, opts) do
      msg_id = Keyword.get_lazy(opts, :message_id, &Send.generate_message_id/0)
      phash = participant_list_hash_v2(devices)

      node =
        build_message_node(%{
          group: group_jid,
          id: msg_id,
          phash: phash,
          participants: participant_nodes,
          skmsg: body_envelope,
          message: message,
          identity: include_identity? && device,
          addressing_mode: Keyword.get(opts, :addressing_mode)
        })

      case Session.send_node(server, node) do
        :ok ->
          # Both the sender key and the per-device 1:1 sessions are already
          # stored, each inside the lock it was encrypted under.
          _ = RecentCache.put(group_id_str, msg_id, body_plaintext, msg_type)
          {:ok, msg_id}

        {:error, reason} ->
          {:error, {:transport, reason}}
      end
    end
  end

  # --- SKDM plaintext (the WaE2E.Message wrapping the wire SKDM bytes) -------

  @doc false
  # The skmsg, the chain to store, and the chain the SKDM must describe: the one BEFORE encrypting.
  @spec seal(GroupSession.t(), binary()) :: {binary(), GroupSession.t(), GroupSession.t()}
  def seal(%GroupSession{} = gs, plaintext) do
    {envelope, advanced} = GroupDecrypt.encrypt_envelope(gs, plaintext)
    {envelope, advanced, gs}
  end

  defp build_skdm_plaintext(group_id_str, %GroupSession{} = gs) do
    wire_skdm = SenderKeyWire.encode_sender_key_distribution_message(skdm_proto(gs))

    %WAWebProtobufsE2E.Message{
      senderKeyDistributionMessage: %WAWebProtobufsE2E.SenderKeyDistributionMessage{
        groupID: group_id_str,
        axolotlSenderKeyDistributionMessage: wire_skdm
      }
    }
    |> WAWebProtobufsE2E.Message.encode()
    |> IO.iodata_to_binary()
  end

  defp skdm_proto(%GroupSession{} = gs) do
    libsignal = GroupSession.to_distribution(gs)

    %WireSKDM{
      id: libsignal.id,
      iteration: libsignal.iteration,
      chainKey: libsignal.chainKey,
      signingKey: libsignal.signingKey
    }
  end

  # --- Fanout ----------------------------------------------------------------

  defp fanout_skdm(server, %Device{} = device, devices, skdm_plaintext, enc_attrs, opts) do
    # Same fanout shape as DM (`Whatsmeow.Send.parallel_fanout/2`) but
    # we also need the *error* list so we can surface `{:fanout, errs}`
    # when zero devices encrypted — group sends to a moribund group
    # need the diagnostic. Hence the local `Task.async_stream` instead
    # of reusing `parallel_fanout/2`.
    {nodes, errs, any_pkmsg?} =
      devices
      |> Task.async_stream(
        fn ad_jid ->
          {ad_jid, Send.encrypt_plaintext_for_peer(server, device, ad_jid, skdm_plaintext, opts)}
        end,
        max_concurrency: Whatsmeow.Config.send_concurrency(),
        ordered: false,
        timeout: Whatsmeow.Config.fanout_task_timeout_ms(),
        on_timeout: :kill_task
      )
      |> Enum.reduce({[], [], false}, fn
        {:ok, {%JID{} = ad_jid, {:ok, envelope, enc_type, _new_sess}}},
        {nodes_acc, errs_acc, pkmsg?} ->
          participant = build_participant_node(ad_jid, envelope, enc_type, enc_attrs)
          {[participant | nodes_acc], errs_acc, pkmsg? or enc_type == "pkmsg"}

        {:ok, {%JID{} = ad_jid, {:error, reason}}}, {nodes_acc, errs_acc, pkmsg?} ->
          Logger.warning(
            "[whatsmeow] group fanout: skipped #{JID.to_string(ad_jid)}: #{inspect(reason)}"
          )

          {nodes_acc, [{ad_jid, reason} | errs_acc], pkmsg?}

        {:exit, reason}, {nodes_acc, errs_acc, pkmsg?} ->
          Logger.warning("[whatsmeow] group fanout: task crashed: #{inspect(reason)}")
          {nodes_acc, [{:task_crashed, reason} | errs_acc], pkmsg?}
      end)

    case {nodes, errs} do
      {[], [_ | _]} ->
        {:error, {:fanout, Enum.reverse(errs)}}

      {[], []} ->
        {:error, :no_devices_resolved}

      _ ->
        {:ok, Enum.reverse(nodes), any_pkmsg?}
    end
  end

  defp build_participant_node(%JID{} = ad_jid, envelope, enc_type, enc_attrs)
       when enc_type in ["msg", "pkmsg"] do
    Node.new(
      "to",
      %{"jid" => ad_jid},
      [Node.new("enc", Map.merge(enc_attrs, %{"v" => "2", "type" => enc_type}), envelope)]
    )
  end

  # Go's `prepareMessageNode` (`send.go:1206-1212`): an edit, a reaction or a poll
  # vote tells members to stay silent if they cannot decrypt. In a group only the
  # per-device SKDM envelopes carry it; `mediatype` goes on the skmsg instead.
  defp hide_attrs(msg_type, message),
    do: Map.take(Send.enc_attrs(msg_type, message, Send.edit_attribute(message)), ["decrypt-fail"])

  # --- Outer <message> node --------------------------------------------------

  @doc false
  # The outer `<message>`: Go's `prepareMessageNode` + `getMessageContent` + the
  # skmsg `sendGroup` appends (`send.go:813-823`, `1194-1232`). Public for tests.
  @spec build_message_node(map()) :: Node.t()
  def build_message_node(%{group: %JID{} = group_jid, message: message} = n) do
    msg_type = Send.message_type(message)

    attrs =
      %{"id" => n.id, "type" => msg_type, "to" => group_jid, "phash" => n.phash}
      |> put_if("addressing_mode", n[:addressing_mode])
      |> put_if("edit", Send.edit_attribute(message))

    skmsg_attrs = put_if(%{"v" => "2", "type" => "skmsg"}, "mediatype", media_type(message))

    identity = if n[:identity], do: [Send.device_identity_node(n.identity)], else: []

    children =
      [Node.new("participants", %{}, n.participants)] ++
        identity ++
        Send.declaration_nodes(msg_type, message) ++
        [Node.new("enc", skmsg_attrs, n.skmsg)]

    Node.new("message", attrs, children)
  end

  defp put_if(map, _key, nil), do: map
  defp put_if(map, key, value), do: Map.put(map, key, value)

  # Go's `getMediaTypeFromMessage` (`send.go:950-991`), in full: on a group it
  # names the skmsg. (The DM path keeps its narrower list; see `Send.enc_attrs/3`.)
  @media_fields [
    imageMessage: "image",
    stickerMessage: "sticker",
    documentMessage: "document",
    contactMessage: "vcard",
    contactsArrayMessage: "contact_array",
    listMessage: "list",
    listResponseMessage: "list_response",
    buttonsResponseMessage: "buttons_response",
    orderMessage: "order",
    productMessage: "product",
    interactiveResponseMessage: "native_flow_response"
  ]

  defp media_type(%WAWebProtobufsE2E.Message{} = msg), do: msg |> Send.unwrap_for_type() |> kind()

  defp kind(%{extendedTextMessage: %{title: t}}) when not is_nil(t), do: "url"
  defp kind(%{audioMessage: %{PTT: true}}), do: "ptt"
  defp kind(%{audioMessage: a}) when not is_nil(a), do: "audio"
  defp kind(%{videoMessage: %{gifPlayback: true}}), do: "gif"
  defp kind(%{videoMessage: v}) when not is_nil(v), do: "video"

  defp kind(msg),
    do: Enum.find_value(@media_fields, fn {field, name} -> Map.get(msg, field) && name end)

  # --- Participants ----------------------------------------------------------

  defp fetch_participants(server, group_jid, opts) do
    case Keyword.fetch(opts, :participants) do
      {:ok, [_ | _] = list} -> {:ok, list, Keyword.get(opts, :addressing_mode)}
      {:ok, _} -> {:error, :no_participants}
      :error -> members(server, group_jid, opts)
    end
  end

  # Status has no member list to ask for: `Whatsmeow.Status.send/3` supplies the recipients.
  defp members(_server, %JID{server: "broadcast"}, _opts), do: {:error, :no_participants}

  defp members(server, group_jid, opts) do
    case GroupIQ.get_group_info(server, group_jid, opts) do
      {:ok, %GroupIQ.Info{participants: [_ | _] = ps, addressing_mode: mode}} ->
        {:ok, Enum.map(ps, & &1.jid), mode}

      {:ok, %GroupIQ.Info{}} ->
        {:error, :no_participants}

      {:error, _} = err ->
        err
    end
  end

  defp resolve_devices(server, participants, %Device{} = device, opts) do
    timeout = Keyword.get(opts, :device_timeout, 10_000)

    case User.get_user_devices(server, participants, timeout: timeout) do
      {:ok, devices} ->
        filtered = strip_own_and_hosted(devices, device)

        case filtered do
          [] -> {:error, :no_devices_resolved}
          _ -> {:ok, filtered}
        end

      {:error, _} = err ->
        err
    end
  end

  # This device under both of its names: a LID group lists us as `<lid>:<device>`. It was handed
  # `device.jid`, a string, where it matched only a `%JID{}`: every group send crashed here.
  @doc false
  @spec strip_own_and_hosted([JID.t()], Device.t()) :: [JID.t()]
  def strip_own_and_hosted(devices, %Device{jid: jid, lid: lid}) do
    own =
      for s <- [jid, lid], is_binary(s), {:ok, %JID{} = j} <- [JID.parse(s)], do: {j.user, j.device}

    Enum.reject(devices, fn ad -> hosted_server?(ad.server) or {ad.user, ad.device} in own end)
  end

  defp hosted_server?(server),
    do: server == JID.hosted_server() or server == JID.hosted_lid_server()

  # --- Hashing ---------------------------------------------------------------

  @doc """
  WhatsApp's `phash` over a participant device list.

  `participant_list_hash_v2([ad_jid, ...]) -> "2:" <> base64-no-pad(SHA256(joined_ad_jids))[:8]`

  Devices are sorted lexicographically by their canonical wire string,
  joined with no separator, SHA-256'd, first 6 bytes Base64-URL-no-pad-encoded.

  Mirrors Go's `participantListHashV2` (`send.go:676`).
  """
  @spec participant_list_hash_v2([JID.t()]) :: String.t()
  def participant_list_hash_v2(devices) when is_list(devices) do
    sorted =
      devices
      |> Enum.map(&JID.to_string/1)
      |> Enum.sort()
      |> Enum.join("")

    digest = :crypto.hash(:sha256, sorted)
    "2:" <> Base.encode64(binary_part(digest, 0, 6), padding: false)
  end

  # --- Persistence -----------------------------------------------------------

  defp load_or_new_group_session(our_jid, group_id_str, sender_id, sender_key_id) do
    case Adapter.load_sender_key(our_jid, group_id_str, sender_id) do
      {:ok, %GroupSession{signing_priv: priv} = gs}
      when is_binary(priv) and byte_size(priv) == 32 ->
        {:ok, gs}

      # No stored key, or one from before signing keys were persisted — start a
      # fresh chain rather than sending with a key we can't sign for.
      _ ->
        {:ok, GroupSession.new(sender_key_id)}
    end
  end

  defp persist_group_session(our_jid, group_id_str, sender_id, %GroupSession{} = gs),
    do: Adapter.save_sender_key(our_jid, group_id_str, sender_id, gs)

  # --- Helpers ---------------------------------------------------------------

  # `status@broadcast` rides the same pipeline (Go `send.go:420`); its members are the recipients.
  defp to_group_jid(%JID{server: "g.us"} = jid), do: {:ok, jid}
  defp to_group_jid(%JID{user: "status", server: "broadcast"} = jid), do: {:ok, jid}
  defp to_group_jid(%JID{}), do: {:error, :invalid_group_jid}

  defp to_group_jid(bin) when is_binary(bin) do
    case JID.parse(bin) do
      {:ok, %JID{} = jid} -> to_group_jid(jid)
      _ -> {:error, :invalid_group_jid}
    end
  end

  defp to_group_jid(_), do: {:error, :invalid_group_jid}
end
