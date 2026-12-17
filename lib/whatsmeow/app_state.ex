defmodule Whatsmeow.AppState do
  @moduledoc """
  App state (the settings every linked device shares: archive, pin, mute, read, star, contact and
  push names): keep a collection in sync, send our own changes, and keep the phone's sync keys.

  Ports Go's `appstate.go` (`fetchAppState`, `sendAppState`, `requestAppStateKeys`) and
  `message.go#handleAppStateSyncKeyShare`. Call from outside the session process: it blocks on IQs.

      Whatsmeow.AppState.send_patch(session, Whatsmeow.AppState.Actions.archive(chat, true))
  """

  require Logger

  alias Whatsmeow.AppState.{Encode, Keys, Patches, Store, Sync}
  alias Whatsmeow.AppState.Sync.PatchList
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Media
  alias Whatsmeow.AppState.Actions
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID
  alias Whatsmeow.Store.Schemas.Device

  @namespace "w:sync:app:state"
  @max_rounds 50

  # --- One chat, by phone number (what a bot's inbox needs) ---------------------------

  @doc """
  Archive (`true`) or unarchive the 1:1 chat with `phone_digits`; `:ok` once the server took it.
  The chat may be filed under the number or, since the LID migration, under the contact's LID:
  both are sent in one patch when `Whatsmeow.LIDMap` knows the LID.
  """
  @spec archive_chat(pid() | String.t(), String.t(), boolean()) :: :ok | {:error, term()}
  def archive_chat(session, phone_digits, archive?) when is_boolean(archive?),
    do: send_ok(session, chat_patch(:archive, pn_jid(phone_digits), lid_of(phone_digits), archive?))

  @doc "Mark the 1:1 chat with `phone_digits` read (`true`) or unread; as `archive_chat/3`."
  @spec mark_chat_as_read(pid() | String.t(), String.t(), boolean()) :: :ok | {:error, term()}
  def mark_chat_as_read(session, phone_digits, read?) when is_boolean(read?),
    do: send_ok(session, chat_patch(:read, pn_jid(phone_digits), lid_of(phone_digits), read?))

  @doc "One patch for `action` (`:archive` | `:read`) on the chat's number and, if given, its LID."
  @spec chat_patch(:archive | :read, JID.t(), JID.t() | nil, boolean()) :: Actions.patch()
  def chat_patch(action, %JID{} = pn, lid, on?) do
    build = fn jid ->
      if action == :archive, do: Actions.archive(jid, on?), else: Actions.mark_chat_read(jid, on?)
    end

    patches = Enum.map(Enum.reject([pn, lid], &is_nil/1), build)
    %{name: hd(patches).name, mutations: Enum.flat_map(patches, & &1.mutations)}
  end

  defp pn_jid(digits), do: JID.new(String.replace(digits, ~r/\D/, ""), JID.default_user_server())
  defp lid_of(digits), do: digits |> pn_jid() |> Whatsmeow.LIDMap.lid_for()

  defp send_ok(session, patch) do
    case send_patch(session, patch) do
      {:ok, _mutations} -> :ok
      {:error, _} = err -> err
    end
  end

  # --- Background sync (what the session triggers) -----------------------------------

  # One device syncs one collection at a time: a key share and a `server_sync` can land
  # together, and two decodes of the same patch would double-apply it (Go's `appStateSyncLock`).
  # Every mutation goes out as `%Events.AppStateMutation{}`, then `%Events.AppStateSyncComplete{}`.
  @doc "Sync `names` for `device_id` off the session process, broadcasting the changes. Never raises."
  @spec run_in_background(String.t(), [String.t()], keyword()) :: :ok
  def run_in_background(device_id, names, opts \\ []) do
    if Application.get_env(:whatsmeow_ex, :app_state_sync, true) and
         is_pid(Process.whereis(Whatsmeow.Media.TaskSup)) do
      {:ok, _} =
        Task.Supervisor.start_child(Whatsmeow.Media.TaskSup, fn ->
          sync_and_broadcast(device_id, names, opts)
        end)
    end

    :ok
  end

  defp sync_and_broadcast(device_id, names, opts) do
    # A missing key stops the round: the phone's one key share carries every key and restarts the
    # sync of all collections, so asking again per collection only sent it the same request 5 times.
    :global.trans({{__MODULE__, device_id}, self()}, fn ->
      Enum.reduce_while(names, :ok, &sync_step(device_id, &1, opts, &2))
    end)
  end

  defp sync_step(device_id, name, opts, :ok) do
    if sync_one(device_id, name, opts) == :awaiting_keys, do: {:halt, :ok}, else: {:cont, :ok}
  end

  defp sync_one(device_id, name, opts) do
    full? = local_version(device_id, name) == 0

    case sync(device_id, name, opts) do
      {:ok, muts, version} ->
        Enum.each(events_to_emit(full?, muts), fn m ->
          Whatsmeow.Notifications.broadcast(device_id, %Whatsmeow.Types.Events.AppStateMutation{
            device_id: device_id,
            collection: name,
            operation: m.operation,
            index: m.index,
            action: m.action,
            version: m.version,
            full_sync?: full?
          })
        end)

        Whatsmeow.Notifications.broadcast(device_id, %Whatsmeow.Types.Events.AppStateSyncComplete{
          device_id: device_id,
          collection: name,
          version: version,
          full_sync?: full?
        })

      {:error, {:key_not_found, _}} ->
        :awaiting_keys

      {:error, reason} ->
        Logger.warning(
          "[whatsmeow] #{device_id}: app-state sync of #{name} failed: #{inspect(reason)}"
        )
    end
  rescue
    e ->
      Logger.warning(
        "[whatsmeow] #{device_id}: app-state sync of #{name} crashed: " <>
          Exception.format(:error, e, __STACKTRACE__)
      )
  end

  defp our_jid(session) do
    case Session.get_device(session) do
      {:ok, %Device{jid: jid}} when is_binary(jid) and jid != "" -> {:ok, jid}
      {:ok, _unpaired} -> {:error, :not_paired}
      err -> err
    end
  end

  # Go's `EmitAppStateEventsOnFullSync` (default off): a first snapshot replays every contact and
  # chat setting, thousands of events nobody asked for. (Unset used to reach `not nil` and raise.)
  @doc false
  @spec events_to_emit(boolean(), list()) :: list()
  def events_to_emit(full?, muts) do
    if full? and not Application.get_env(:whatsmeow_ex, :app_state_events_on_full_sync, false),
      do: [],
      else: muts
  end

  defp local_version(session, name) do
    case Session.get_device(session) do
      {:ok, %Device{jid: jid}} when is_binary(jid) -> Store.get_version(jid, name).version
      _ -> 0
    end
  end

  # --- Sync ------------------------------------------------------------------------

  # Opts: `:full_sync?` (drop local state and replay from a snapshot), `:only_if_not_synced?`
  # (skip a collection already at version > 0). `{:error, {:key_not_found, ids}}` means the phone
  # was asked for those keys; the sync reruns when they arrive.
  @doc "Bring collection `name` up to date; `{:ok, mutations, version}`. Go `fetchAppState`."
  @spec sync(pid() | String.t(), String.t(), keyword()) ::
          {:ok, [Patches.Mutation.t()], non_neg_integer()} | {:error, term()}
  def sync(session, name, opts \\ []) do
    with {:ok, our_jid} <- our_jid(session) do
      if opts[:full_sync?], do: Store.reset(our_jid, name)
      state = Store.get_version(our_jid, name)

      if state.version > 0 and opts[:only_if_not_synced?],
        do: {:ok, [], state.version},
        else: fetch_loop(session, our_jid, name, state, state.version == 0, [], 0)
    end
  end

  defp fetch_loop(_session, _jid, _name, _state, _snapshot?, _acc, round) when round >= @max_rounds,
    do: {:error, :too_many_rounds}

  defp fetch_loop(session, our_jid, name, state, snapshot?, acc, round) do
    with {:ok, list} <-
           Sync.fetch_patches(session, name, state.version, return_snapshot?: snapshot?),
         {:ok, list} <- resolve_external(session, list),
         {:ok, muts, state2} <- decode(session, our_jid, list, state) do
      if list.has_more_patches?,
        do: fetch_loop(session, our_jid, name, state2, false, acc ++ muts, round + 1),
        else: {:ok, acc ++ muts, state2.version}
    end
  end

  defp decode(session, our_jid, %PatchList{} = list, state) do
    case Patches.decode(our_jid, list, state) do
      {:ok, muts, st} ->
        {:ok, muts, st}

      {:error, {:key_not_found, _}, _st} ->
        ids = Patches.missing_key_ids(our_jid, list)
        _ = request_keys(session, ids)
        {:error, {:key_not_found, ids}}

      {:error, reason, _st} ->
        {:error, reason}
    end
  end

  # Go `ParsePatchList`'s download step: a snapshot always comes as a CDN blob, and a big patch
  # may keep its mutations there too (`appstate/decode.go:39-96`).
  defp resolve_external(session, %PatchList{} = list) do
    with {:ok, snapshot} <- download_snapshot(session, list.snapshot),
         {:ok, patches} <- download_patches(session, list.patches) do
      {:ok, %PatchList{list | snapshot: snapshot, patches: patches}}
    end
  end

  defp download_snapshot(_session, nil), do: {:ok, nil}
  defp download_snapshot(_session, %WAServerSync.SyncdSnapshot{} = ss), do: {:ok, ss}

  defp download_snapshot(session, %WAServerSync.ExternalBlobReference{} = ref) do
    with {:ok, raw} <- download(session, ref), do: proto(WAServerSync.SyncdSnapshot, raw)
  end

  defp download_patches(session, patches) do
    Enum.reduce_while(patches, {:ok, []}, fn
      %WAServerSync.SyncdPatch{externalMutations: %WAServerSync.ExternalBlobReference{} = ref} = p,
      {:ok, acc} ->
        with {:ok, raw} <- download(session, ref),
             {:ok, %WAServerSync.SyncdMutations{mutations: [_ | _] = ms}} <-
               proto(WAServerSync.SyncdMutations, raw) do
          {:cont, {:ok, acc ++ [%{p | mutations: ms}]}}
        else
          {:ok, _empty} -> {:halt, {:error, :empty_external_mutations}}
          err -> {:halt, err}
        end

      p, {:ok, acc} ->
        {:cont, {:ok, acc ++ [p]}}
    end)
  end

  defp download(session, %WAServerSync.ExternalBlobReference{} = ref) do
    with {:ok, conn} <- Media.Refresh.refresh(session) do
      Media.Download.fetch_and_decrypt(
        %{
          kind: :app_state,
          direct_path: ref.directPath,
          media_key: ref.mediaKey,
          file_sha256: ref.fileSHA256,
          file_enc_sha256: ref.fileEncSHA256,
          file_length: ref.fileSizeBytes
        },
        media_conn: conn
      )
    end
  end

  defp proto(mod, raw) do
    {:ok, mod.decode(raw)}
  rescue
    e -> {:error, {:proto_decode, Exception.message(e)}}
  end

  # --- Send ------------------------------------------------------------------------

  # On a 409 the server hands back the patches we were missing; they are applied and the send
  # retried once, as Go does. Success resyncs the collection, so local state advances.
  @doc "Send a patch from `AppState.Actions`; `{:ok, mutations}` from the resync after it. Go `SendAppState`."
  @spec send_patch(pid() | String.t(), Whatsmeow.AppState.Actions.patch(), keyword()) ::
          {:ok, [Patches.Mutation.t()]} | {:error, term()}
  def send_patch(session, %{name: _, mutations: [_ | _]} = patch, opts \\ []) do
    with {:ok, our_jid} <- our_jid(session) do
      do_send(session, our_jid, patch, Keyword.get(opts, :retry?, true), opts)
    end
  end

  defp do_send(session, our_jid, %{name: name} = patch, retry?, opts) do
    state = Store.get_version(our_jid, name)

    with {:ok, key_id} <- latest_key(our_jid),
         {:ok, %{data: data}} <- Store.get_key(our_jid, key_id) do
      ts = Keyword.get_lazy(opts, :timestamp_ms, fn -> System.os_time(:millisecond) end)
      prev = fn index_mac, _i -> Store.get_mutation_mac(our_jid, name, index_mac) end

      {bytes, _} =
        Encode.build_syncd_patch(patch.mutations, Keys.expand(data), key_id, state, name, ts, prev)

      case Session.send_iq(session, build_send_iq(name, state.version, bytes, opts), 30_000) do
        {:ok, resp} -> on_send_reply(session, our_jid, patch, state, resp, retry?, opts)
        err -> err
      end
    end
  end

  defp latest_key(our_jid) do
    case Store.latest_key_id(our_jid) do
      {:ok, id} -> {:ok, id}
      :not_found -> {:error, :no_app_state_keys}
    end
  end

  defp on_send_reply(session, our_jid, %{name: name} = patch, state, resp, retry?, opts) do
    collection = resp |> Node.get_child("sync") |> then(&(&1 && Node.get_child(&1, "collection")))

    cond do
      Node.attr(resp, "type") == "error" ->
        {:error, {:iq_error, resp}}

      is_nil(collection) ->
        {:error, :missing_collection}

      Node.attr(collection, "type") == "error" ->
        conflict(
          session,
          our_jid,
          patch,
          state,
          collection,
          resp,
          retry? and error_code(collection) == "409",
          opts
        )

      true ->
        with {:ok, muts, _v} <- sync(session, name), do: {:ok, muts}
    end
  end

  defp conflict(_session, _jid, _patch, _state, collection, _resp, false, _opts),
    do: {:error, {:app_state_update, error_code(collection)}}

  defp conflict(session, our_jid, patch, state, _collection, resp, true, opts) do
    with {:ok, list} <- Sync.parse_patch_list(resp),
         {:ok, list} <- resolve_external(session, list),
         {:ok, _muts, _st} <- decode(session, our_jid, list, state) do
      do_send(session, our_jid, patch, false, opts)
    end
  end

  defp error_code(collection) do
    case Node.get_child(collection, "error") do
      %Node{} = e -> Node.attr(e, "code")
      _ -> nil
    end
  end

  @doc "The `<iq>` carrying one encoded patch for collection `name` at `version`. Go `sendAppState`."
  @spec build_send_iq(String.t(), non_neg_integer(), binary(), keyword()) :: Node.t()
  def build_send_iq(name, version, patch_bytes, opts \\ []) do
    collection =
      Node.new(
        "collection",
        %{"name" => name, "version" => Integer.to_string(version), "return_snapshot" => "false"},
        [
          Node.new("patch", %{}, patch_bytes)
        ]
      )

    Node.new(
      "iq",
      %{
        "id" => Keyword.get_lazy(opts, :id, &Whatsmeow.IQ.generate_id/0),
        "xmlns" => @namespace,
        "type" => "set",
        "to" => %Whatsmeow.Types.JID{user: "", server: "s.whatsapp.net"}
      },
      [Node.new("sync", %{}, [collection])]
    )
  end

  # --- Keys ------------------------------------------------------------------------

  @doc "Store the keys from the phone's `AppStateSyncKeyShare`; returns how many were new. Go `handleAppStateSyncKeyShare`."
  @spec store_key_share(String.t(), WAWebProtobufsE2E.AppStateSyncKeyShare.t()) :: non_neg_integer()
  def store_key_share(our_jid, %WAWebProtobufsE2E.AppStateSyncKeyShare{keys: keys}) do
    Enum.count(keys || [], fn %{keyID: %{keyID: id}, keyData: kd} ->
      fp =
        kd.fingerprint
        |> then(&(&1 && WAWebProtobufsE2E.AppStateSyncKeyFingerprint.encode(&1)))
        |> to_bin()

      case Store.get_key(our_jid, id) do
        # Go keeps the first copy and ignores a different one under the same id.
        {:ok, _} ->
          false

        :not_found ->
          Store.put_key(our_jid, id, %{
            data: kd.keyData,
            fingerprint: fp,
            timestamp: kd.timestamp || 0
          }) == :ok
      end
    end)
  end

  defp to_bin(nil), do: <<>>
  defp to_bin(iodata), do: IO.iodata_to_binary(iodata)

  @doc "Ask our phone for app-state keys we lack (`APP_STATE_SYNC_KEY_REQUEST`). Go `requestAppStateKeys`."
  @spec request_keys(pid() | String.t(), [binary()]) :: {:ok, String.t()} | :ok | {:error, term()}
  def request_keys(_session, []), do: :ok

  def request_keys(session, key_ids) do
    Logger.info("[whatsmeow] asking the phone for #{length(key_ids)} app-state key(s)")
    Whatsmeow.Send.send_peer_message(session, build_key_request(key_ids))
  end

  @doc "The peer message that asks our phone for `key_ids`."
  @spec build_key_request([binary()]) :: WAWebProtobufsE2E.Message.t()
  def build_key_request(key_ids) do
    %WAWebProtobufsE2E.Message{
      protocolMessage: %WAWebProtobufsE2E.ProtocolMessage{
        type: :APP_STATE_SYNC_KEY_REQUEST,
        appStateSyncKeyRequest: %WAWebProtobufsE2E.AppStateSyncKeyRequest{
          keyIDs: Enum.map(key_ids, &%WAWebProtobufsE2E.AppStateSyncKeyId{keyID: &1})
        }
      }
    }
  end
end
