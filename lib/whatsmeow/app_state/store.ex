defmodule Whatsmeow.AppState.Store do
  @moduledoc """
  Persistence for app state: the phone's sync keys, each collection's version + LTHash, and the
  mutation MACs a later REMOVE needs. Backed by DETS when the Signal store is DETS, else Postgres.

  Mirrors Go's `store.AppStateKeyStore` + `store.AppStateStore` (`store/sqlstore/store.go`).
  With neither backend up (unit tests without a Repo) reads miss and writes return `{:error, :no_store}`.
  """

  import Ecto.Query, only: [from: 2]

  alias Whatsmeow.AppState.Hash
  alias Whatsmeow.Repo
  alias Whatsmeow.Signal.Store.Adapter
  alias Whatsmeow.Signal.Store.DETS
  alias Whatsmeow.Store.Schemas.{AppStateMutationMAC, AppStateSyncKey, AppStateVersion}

  @table :whatsmeow_dets_app_state

  @type key :: %{data: binary(), fingerprint: binary(), timestamp: integer()}

  # --- Sync keys ---------------------------------------------------------------

  @doc "Store an app-state sync key the phone shared (`AppStateSyncKeyShare`)."
  @spec put_key(String.t(), binary(), key()) :: :ok | {:error, term()}
  def put_key(our_jid, key_id, %{data: data, fingerprint: fp, timestamp: ts}) do
    case backend() do
      :dets ->
        dets_write(&:dets.insert(&1, {{:key, our_jid, key_id}, {data, fp, ts}}))

      :postgres ->
        %{jid: our_jid, key_id: key_id, key_data: data, fingerprint: fp, timestamp: ts}
        |> then(&Repo.insert_all(AppStateSyncKey, [&1], on_conflict: :nothing))
        |> then(fn _ -> :ok end)

      :none ->
        {:error, :no_store}
    end
  end

  @doc "Fetch one stored sync key by id."
  @spec get_key(String.t(), binary()) :: {:ok, key()} | :not_found
  def get_key(our_jid, key_id) do
    case backend() do
      :dets ->
        case dets(&:dets.lookup(&1, {:key, our_jid, key_id})) do
          [{_, {data, fp, ts}}] -> {:ok, %{data: data, fingerprint: fp, timestamp: ts}}
          _ -> :not_found
        end

      :postgres ->
        # Bound: primary-key lookup, one row.
        case Repo.get_by(AppStateSyncKey, jid: our_jid, key_id: key_id) do
          %AppStateSyncKey{key_data: d, fingerprint: fp, timestamp: ts} ->
            {:ok, %{data: d, fingerprint: fp, timestamp: ts}}

          nil ->
            :not_found
        end

      :none ->
        :not_found
    end
  end

  @doc "The id of the newest sync key (highest timestamp): the one new patches are encrypted with."
  @spec latest_key_id(String.t()) :: {:ok, binary()} | :not_found
  def latest_key_id(our_jid) do
    case backend() do
      :dets ->
        # Bound: a device holds a handful of keys (one per phone key rotation).
        latest(dets(&:dets.match(&1, {{:key, our_jid, :"$1"}, {:_, :_, :"$2"}})))

      :postgres ->
        q =
          from(k in AppStateSyncKey,
            where: k.jid == ^our_jid,
            order_by: [desc: k.timestamp],
            limit: 1,
            select: k.key_id
          )

        case Repo.one(q) do
          nil -> :not_found
          id -> {:ok, id}
        end

      :none ->
        :not_found
    end
  end

  defp latest(rows) when is_list(rows) and rows != [] do
    [id, _ts] = Enum.max_by(rows, fn [_id, ts] -> ts end)
    {:ok, id}
  end

  defp latest(_), do: :not_found

  # --- Version + hash ----------------------------------------------------------

  @doc "The collection's stored version and LTHash; `Hash.new()` (version 0) when never synced."
  @spec get_version(String.t(), String.t()) :: Hash.t()
  def get_version(our_jid, name) do
    case backend() do
      :dets ->
        case dets(&:dets.lookup(&1, {:version, our_jid, name})) do
          [{_, {v, h}}] -> %Hash{version: v, hash: h}
          _ -> Hash.new()
        end

      :postgres ->
        case Repo.get_by(AppStateVersion, jid: our_jid, name: name) do
          %AppStateVersion{version: v, hash: h} -> %Hash{version: v, hash: h}
          nil -> Hash.new()
        end

      :none ->
        Hash.new()
    end
  end

  # Go's `storeMACs` (`appstate/decode.go:230`).
  @doc "Record a decoded patch: new version + hash, REMOVEd index MACs dropped, SET ones added."
  @spec record_patch(String.t(), String.t(), Hash.t(), [binary()], [{binary(), binary()}]) ::
          :ok | {:error, term()}
  def record_patch(our_jid, name, %Hash{version: v, hash: h}, removed, added) do
    case backend() do
      :dets ->
        dets_write(&dets_record(&1, our_jid, name, {v, h}, removed, added))

      :postgres ->
        postgres_apply(our_jid, name, v, h, removed, added)

      :none ->
        {:error, :no_store}
    end
  end

  defp dets_record(t, our_jid, name, version_hash, removed, added) do
    :dets.insert(t, {{:version, our_jid, name}, version_hash})
    Enum.each(removed, &:dets.delete(t, {:mac, our_jid, name, &1}))
    :dets.insert(t, Enum.map(added, fn {i, val} -> {{:mac, our_jid, name, i}, val} end))
  end

  defp postgres_apply(our_jid, name, v, h, removed, added) do
    Repo.transaction(fn ->
      Repo.insert_all(AppStateVersion, [%{jid: our_jid, name: name, version: v, hash: h}],
        on_conflict: {:replace, [:version, :hash]},
        conflict_target: [:jid, :name]
      )

      if removed != [] do
        Repo.delete_all(
          from(m in AppStateMutationMAC,
            where: m.jid == ^our_jid and m.name == ^name and m.index_mac in ^removed
          )
        )
      end

      added
      |> Enum.map(fn {i, val} ->
        %{jid: our_jid, name: name, version: v, index_mac: i, value_mac: val}
      end)
      |> Enum.chunk_every(1_000)
      |> Enum.each(&Repo.insert_all(AppStateMutationMAC, &1, on_conflict: :nothing))
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  @doc "The value MAC of the latest SET on `index_mac`, or `nil`. Go's `GetAppStateMutationMAC`."
  @spec get_mutation_mac(String.t(), String.t(), binary()) :: binary() | nil
  def get_mutation_mac(our_jid, name, index_mac) do
    case backend() do
      :dets ->
        case dets(&:dets.lookup(&1, {:mac, our_jid, name, index_mac})) do
          [{_, val}] -> val
          _ -> nil
        end

      :postgres ->
        # Bound: (jid, name, index_mac) index, newest version, one row.
        Repo.one(
          from(m in AppStateMutationMAC,
            where: m.jid == ^our_jid and m.name == ^name and m.index_mac == ^index_mac,
            order_by: [desc: m.version],
            limit: 1,
            select: m.value_mac
          )
        )

      :none ->
        nil
    end
  end

  @doc "Forget a collection (version, hash and MACs) before a full resync. Go's `DeleteAppStateVersion`."
  @spec reset(String.t(), String.t()) :: :ok | {:error, term()}
  def reset(our_jid, name) do
    case backend() do
      :dets ->
        dets_write(fn t ->
          :dets.delete(t, {:version, our_jid, name})
          :dets.match_delete(t, {{:mac, our_jid, name, :_}, :_})
        end)

      :postgres ->
        Repo.delete_all(from(v in AppStateVersion, where: v.jid == ^our_jid and v.name == ^name))

        Repo.delete_all(
          from(m in AppStateMutationMAC, where: m.jid == ^our_jid and m.name == ^name)
        )

        :ok

      :none ->
        {:error, :no_store}
    end
  end

  # --- Backend -----------------------------------------------------------------

  defp backend do
    cond do
      Adapter.impl() == DETS -> :dets
      Code.ensure_loaded?(Repo) and is_pid(Process.whereis(Repo)) -> :postgres
      true -> :none
    end
  end

  # Runs a read `fun` on the open table: its result, or `nil` if the table won't open.
  defp dets(fun) do
    case DETS.open_table(@table) do
      {:ok, t} -> fun.(t)
      {:error, _} -> nil
    end
  end

  # Runs a write `fun` on the open table and syncs it. A table that won't open is an
  # `{:error, _}`, not `nil`: every caller matches `:ok | {:error, _}` (the `with` in
  # `AppState.Patches` raised `WithClauseError` on the old `nil`).
  defp dets_write(fun) do
    case DETS.open_table(@table) do
      {:ok, t} -> with :ok <- fun.(t), do: :dets.sync(t)
      {:error, _} = err -> err
    end
  end
end
