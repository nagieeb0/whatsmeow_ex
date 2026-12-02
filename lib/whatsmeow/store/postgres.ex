defmodule Whatsmeow.Store.Postgres do
  @moduledoc """
  Ecto/Postgres-backed implementation of `Whatsmeow.Store`.

  All operations run against `Whatsmeow.Repo`. The repo must be started by
  the host application (see `Whatsmeow.Application`).
  """

  @behaviour Whatsmeow.Store

  alias Ecto.Adapters.SQL
  alias Whatsmeow.Repo
  alias Whatsmeow.Signal.Address
  alias Whatsmeow.Store.Schemas

  # One peer, one session key.
  #
  # A contact reaches us as a LID (`182909923287057@lid`) and we send to them
  # as a phone number (`201141465543@s.whatsapp.net`). Those are two strings
  # for one physical device, and keying the session store on the string as it
  # arrives gives that device **two Signal ratchets**: inbound advances the
  # LID one, outbound advances the PN one, and the peer — which has exactly
  # one session — sees the counters diverge and can no longer decrypt.
  #
  # The symptom is "waiting for this message" on the recipient's phone,
  # intermittently, worst on whichever device they type on most, and cured by
  # re-pairing only until the first inbound message splits the pair again.
  # Proof: identical identity keys under both forms, per device.
  #
  #     182909923287057@lid          C14880FFA1E1990F
  #     201141465543@s.whatsapp.net  C14880FFA1E1990F
  #
  # Everything is stored under the **LID** form, the direction WhatsApp is
  # migrating toward. This used to resolve the other way, to the phone number,
  # on the reasoning that `get_user_devices/3` answers in phone numbers and so
  # does outbound addressing. That is true of the *wire address* and wrong for
  # the *session key*: a peer whose account finishes migrating stops answering
  # to its number and the split reopens. Upstream Go canonicalises to LID and
  # keeps the phone number only as the `<to>` address.
  #
  # Note these four callbacks are not on the live crypto path — `Whatsmeow.Store`
  # exposes device wrappers only, and the Signal path runs through
  # `Whatsmeow.Signal.Store.Adapter`. They canonicalise anyway, through the same
  # module the live path uses, so a future caller cannot reintroduce the split
  # by picking the other direction. An unmapped peer is left exactly as it is.
  defp canonical(their_id), do: Address.session_key(their_id)

  @impl true
  def new_device(opts) do
    # Construction (including the clamping and XEdDSA subtleties) lives in
    # `Whatsmeow.Store.build_device/1` so every adapter shares one copy.
    opts
    |> Whatsmeow.Store.build_device()
    |> Repo.insert()
  end

  @impl true
  def get_device(device_id) do
    case Repo.get(Schemas.Device, device_id) do
      nil -> {:error, :not_found}
      device -> {:ok, device}
    end
  end

  @impl true
  def get_device_by_client_id(client_id) do
    case Repo.get_by(Schemas.Device, client_id: client_id) do
      nil -> {:error, :not_found}
      device -> {:ok, device}
    end
  end

  @impl true
  @doc """
  List every persisted device row.

  By default returns the full table (legacy behavior — boot paths use
  this). Pass `limit:` and `offset:` opts to paginate. For fleets >10k
  devices, prefer `stream_devices/1` (called inside a Repo.transaction)
  to avoid loading every row into memory at once.
  """
  def list_devices(opts \\ []) do
    case Keyword.get(opts, :limit) do
      nil ->
        Repo.all(Schemas.Device)

      limit when is_integer(limit) and limit > 0 ->
        import Ecto.Query
        offset = Keyword.get(opts, :offset, 0)
        from(d in Schemas.Device, limit: ^limit, offset: ^offset) |> Repo.all()
    end
  end

  @doc """
  Stream every device row in batches of `:batch_size` (default 500).
  Must be called inside a `Repo.transaction/1`.
  """
  @spec stream_devices(keyword()) :: Enumerable.t()
  def stream_devices(opts \\ []) do
    batch = Keyword.get(opts, :batch_size, 500)
    Repo.stream(Schemas.Device, max_rows: batch)
  end

  @impl true
  def put_device(%Schemas.Device{client_id: cid} = device) when is_binary(cid) and cid != "" do
    # UPDATE the row keyed by client_id rather than inserting a second one:
    # pairing rewrites `device.jid`, and the FK cascade (`on_update: :update_all`)
    # then migrates the signal/prekey/session rows to the new jid with it.
    case Repo.get_by(Schemas.Device, client_id: cid) do
      nil ->
        device
        |> Schemas.Device.changeset(Map.from_struct(device))
        |> Repo.insert()
        |> persist_result()

      %Schemas.Device{} = existing ->
        existing
        |> Schemas.Device.changeset(Map.from_struct(device))
        |> Repo.update()
        |> persist_result()
    end
  end

  def put_device(%Schemas.Device{} = device) do
    device
    |> Schemas.Device.changeset(Map.from_struct(device))
    |> Repo.insert(on_conflict: :replace_all, conflict_target: [:jid])
    |> persist_result()
  end

  defp persist_result({:ok, _}), do: :ok
  defp persist_result({:error, %Ecto.Changeset{} = cs}), do: {:error, cs.errors}
  defp persist_result({:error, reason}), do: {:error, reason}

  @impl true
  def delete_device(device_id) do
    case get_device(device_id) do
      {:ok, device} ->
        # Cascade-clean every per-`our_jid` row. Without this, a re-pair
        # against the same WhatsApp account re-uses stale Signal /
        # ratchet state from BEFORE the device was deleted — the new
        # device has fresh identity_key / pre_keys / noise_key, but the
        # surviving `whatsmeow_sessions` row references the old chain
        # so the first outbound `encrypt_signal_envelope` produces an
        # envelope the recipient (and our own counter) can't decrypt.
        # Tables here are every Schema whose row is keyed on a JID we
        # own (`our_jid` / `jid`).
        #
        # All deletes + the final Device row delete run inside ONE
        # transaction so a crash midway leaves the DB consistent (either
        # nothing got deleted, or all of it did). The old form issued
        # ~15 separate round-trips and could leave a half-cleaned device
        # on partial failure.
        jid = device.jid

        Repo.transaction(fn ->
          for {sql, params} <- [
                {"DELETE FROM whatsmeow_sessions WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_identity_keys WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_sender_keys WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_app_state_sync_keys WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_app_state_version WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_app_state_mutation_macs WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_message_secrets WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_chat_settings WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_contacts WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_privacy_tokens WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_event_buffer WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_retry_buffer WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_nct_salt WHERE our_jid = $1", [jid]},
                {"DELETE FROM whatsmeow_pre_keys WHERE jid = $1", [jid]}
              ] do
            # Each table is best-effort against an older migration that has
            # not created it yet.
            #
            # **`mode: :savepoint`, and the old comment claimed it without
            # doing it.** A `try/rescue` catches the Elixir exception, but by
            # then Postgres has already marked the transaction aborted — so
            # every statement after the first missing table failed with
            # `in_failed_sql_transaction` and the whole cascade rolled back.
            # The per-table tolerance the comment describes never worked.
            #
            # A savepoint is what makes one statement's failure local to it.
            case SQL.query(Repo, sql, params, mode: :savepoint) do
              {:ok, _} ->
                :ok

              # A table an older migration has not created, or a column it does
              # not have. `:undefined_column` was missing from this list and
              # cost the function everything it does — see below.
              {:error, %Postgrex.Error{postgres: %{code: code}}}
              when code in [:undefined_table, :undefined_column] ->
                :ok

              {:error, e} ->
                Repo.rollback({:delete_device, e})
            end
          end

          Repo.delete!(device)
        end)
        |> case do
          {:ok, _} ->
            :ok

          # **The result was discarded and `:ok` returned unconditionally.**
          #
          # Combined with the two bugs above, every call did this: the
          # `whatsmeow_lid_map` statement filtered on `our_jid`, a column that
          # table does not have — it is keyed on `lid`/`pn` — so Postgres
          # raised `:undefined_column`, which was not in the tolerated set, so
          # the whole transaction rolled back. Every session, identity key,
          # pre-key and sender key survived a "delete", and the caller was told
          # it had worked.
          #
          # Which is exactly the stale-ratchet condition the comment at the top
          # of this function warns about: the re-paired device gets a fresh
          # identity_key and noise_key while the old `whatsmeow_sessions` row
          # still references the previous chain, so the first outbound envelope
          # is undecryptable. "I unpaired and paired again and it still does not
          # work" is this, and it was unreportable because nothing failed.
          {:error, reason} ->
            {:error, reason}
        end

      {:error, _} = e ->
        e
    end
  end

  @impl true
  def put_identity(our_jid, their_id_raw, identity) do
    their_id = canonical(their_id_raw)

    %Schemas.IdentityKey{}
    |> Schemas.IdentityKey.changeset(%{
      our_jid: our_jid,
      their_id: their_id,
      identity: identity
    })
    |> Repo.insert(
      on_conflict: {:replace, [:identity]},
      conflict_target: [:our_jid, :their_id]
    )
    |> case do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @impl true
  def get_identity(our_jid, their_id_raw) do
    their_id = canonical(their_id_raw)

    case Repo.get_by(Schemas.IdentityKey, our_jid: our_jid, their_id: their_id) do
      nil -> {:error, :not_found}
      rec -> {:ok, rec.identity}
    end
  end

  @impl true
  def put_session(our_jid, their_id_raw, session) do
    their_id = canonical(their_id_raw)

    %Schemas.Session{}
    |> Schemas.Session.changeset(%{our_jid: our_jid, their_id: their_id, session: session})
    |> Repo.insert(
      on_conflict: {:replace, [:session]},
      conflict_target: [:our_jid, :their_id]
    )
    |> case do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @impl true
  def get_session(our_jid, their_id_raw) do
    their_id = canonical(their_id_raw)

    case Repo.get_by(Schemas.Session, our_jid: our_jid, their_id: their_id) do
      nil -> {:error, :not_found}
      rec -> {:ok, rec.session}
    end
  end

  @impl true
  def put_pre_key(jid, key_id, key, uploaded?) do
    %Schemas.PreKey{}
    |> Schemas.PreKey.changeset(%{
      jid: jid,
      key_id: key_id,
      key: key,
      uploaded: uploaded?
    })
    |> Repo.insert(
      on_conflict: {:replace, [:key, :uploaded]},
      conflict_target: [:jid, :key_id]
    )
    |> case do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @impl true
  def get_pre_key(jid, key_id) do
    case Repo.get_by(Schemas.PreKey, jid: jid, key_id: key_id) do
      nil -> {:error, :not_found}
      rec -> {:ok, rec.key}
    end
  end
end
