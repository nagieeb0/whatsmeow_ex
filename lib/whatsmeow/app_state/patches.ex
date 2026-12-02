defmodule Whatsmeow.AppState.Patches do
  @moduledoc """
  Decode a fetched patch list (snapshot + patches) into app-state mutations, checking every MAC and
  advancing the collection's hash state. A port of Go's `Processor.DecodePatches`
  (`appstate/decode.go:138-414`), with the MAC bookkeeping written through `AppState.Store`.
  """

  alias Whatsmeow.AppState.{Decode, Hash, Keys, Store}
  alias Whatsmeow.AppState.Sync.PatchList

  defmodule Mutation do
    @moduledoc "One decoded app-state mutation: Go's `appstate.Mutation`."
    defstruct [
      :operation,
      :index,
      :action,
      :version,
      :index_mac,
      :value_mac,
      :key_id,
      :patch_version
    ]

    @type t :: %__MODULE__{
            operation: :set | :remove,
            index: [String.t()],
            action: WAWebProtobufSyncAction.SyncActionValue.t() | nil,
            version: integer() | nil,
            index_mac: binary(),
            value_mac: binary(),
            key_id: binary(),
            patch_version: non_neg_integer()
          }
  end

  # Errors: `{:key_not_found, key_id}` (the phone hasn't shared it yet), a MAC mismatch, a bad
  # proto; each comes back with the state reached so far (already stored).
  @doc "Decode `list` on top of `state`, storing version, hash and MACs per patch; `{:ok, mutations, state}`."
  @spec decode(String.t(), PatchList.t(), Hash.t(), keyword()) ::
          {:ok, [Mutation.t()], Hash.t()} | {:error, term(), Hash.t()}
  def decode(our_jid, %PatchList{name: name} = list, %Hash{} = state, opts \\ []) do
    ctx = %{jid: our_jid, name: name, validate?: Keyword.get(opts, :validate_macs, true), keys: %{}}

    case snapshot(ctx, list.snapshot, state) do
      {:ok, acc, st, c} -> apply_patches(c, list.patches || [], acc, st)
      {:error, reason, st} -> {:error, reason, st}
    end
  end

  defp apply_patches(_ctx, [], acc, st), do: {:ok, acc, st}

  defp apply_patches(ctx, [p | rest], acc, st) do
    case patch(ctx, p, st) do
      {:ok, muts, st2, c2} -> apply_patches(c2, rest, acc ++ muts, st2)
      {:error, reason, _c} -> {:error, reason, st}
    end
  end

  # --- Snapshot (Go `decodeSnapshot`) -------------------------------------------

  defp snapshot(ctx, nil, state), do: {:ok, [], state, ctx}

  defp snapshot(ctx, %WAServerSync.SyncdSnapshot{} = ss, %Hash{} = state) do
    version = ss.version.version
    sets = Enum.map(ss.records, &%WAServerSync.SyncdMutation{operation: :SET, record: &1})

    {:ok, hashed, _warn} =
      Hash.update(%Hash{state | version: version}, hash_inputs(sets), fn _, _ -> nil end)

    with {:ok, keys, ctx} <- keys(ctx, key_id(ss)),
         :ok <-
           check(
             ctx,
             Hash.snapshot_mac(hashed, ctx.name, keys.snapshot_mac) == ss.mac,
             :mismatching_lthash
           ),
         {:ok, muts, removed, added, ctx} <- mutations(ctx, sets, version),
         :ok <- Store.record_patch(ctx.jid, ctx.name, hashed, removed, added) do
      {:ok, muts, hashed, ctx}
    else
      {:error, reason, _ctx} -> {:error, reason, state}
      {:error, reason} -> {:error, reason, state}
    end
  end

  # --- One patch (Go `validatePatch` + `decodeMutations` + `storeMACs`) -----------

  defp patch(ctx, %WAServerSync.SyncdPatch{} = p, %Hash{} = cur) do
    version = p.version.version

    {:ok, hashed, _warn} =
      Hash.update(
        %Hash{cur | version: version},
        hash_inputs(p.mutations),
        prev_mac(ctx, p.mutations)
      )

    with {:ok, keys, ctx} <- keys(ctx, key_id(p)),
         :ok <- validate_patch(ctx, p, cur, hashed, keys),
         {:ok, muts, removed, added, ctx} <- mutations(ctx, p.mutations, version),
         :ok <- Store.record_patch(ctx.jid, ctx.name, hashed, removed, added) do
      {:ok, muts, hashed, ctx}
    else
      {:error, reason, c} -> {:error, reason, c}
      {:error, reason} -> {:error, reason, ctx}
    end
  end

  # Like WhatsApp Web, a wrong LTHash is forgiven only for the very next version on a non-empty
  # state, and only if the patch MAC is right (`decode.go:338-356`).
  defp validate_patch(%{validate?: false}, _p, _cur, _hashed, _keys), do: :ok

  defp validate_patch(ctx, p, %Hash{} = cur, %Hash{version: v} = hashed, keys) do
    lthash_ok? = Hash.snapshot_mac(hashed, ctx.name, keys.snapshot_mac) == p.snapshotMAC
    empty? = cur.hash == Hash.new().hash

    cond do
      not lthash_ok? and (v != cur.version + 1 or (empty? and v != 1)) ->
        {:error, :mismatching_lthash}

      patch_mac(p, ctx.name, keys, v) != p.patchMAC ->
        {:error, :mismatching_patch_mac}

      true ->
        :ok
    end
  end

  defp patch_mac(p, name, keys, version),
    do:
      Hash.patch_mac(
        p.snapshotMAC || <<>>,
        Enum.map(p.mutations, &value_mac/1),
        version,
        name,
        keys.patch_mac
      )

  # The previous SET's value MAC for an index: earlier in this patch first, else the store.
  defp prev_mac(ctx, mutations) do
    indexed = mutations |> Enum.with_index() |> Enum.map(fn {m, i} -> {i, m} end)

    fn index_mac, i ->
      indexed
      |> Enum.take(i)
      |> Enum.reverse()
      |> Enum.find(fn {_j, m} -> m.record.index.blob == index_mac end)
      |> case do
        {_j, %{operation: :SET} = m} -> value_mac(m)
        {_j, _remove} -> nil
        nil -> Store.get_mutation_mac(ctx.jid, ctx.name, index_mac)
      end
    end
  end

  # --- Mutations (Go `decodeMutation` / `decodeMutations`) -------------------------

  defp mutations(ctx, list, patch_version) do
    list
    |> Enum.reduce_while({:ok, [], [], [], ctx}, &collect(&1, &2, patch_version))
    |> case do
      {:ok, acc, removed, added, c} -> {:ok, Enum.reverse(acc), Enum.reverse(removed), added, c}
      err -> err
    end
  end

  # Go's `patchOutput.RemoveMAC` / `AddMAC`: a REMOVE also cancels a SET earlier in the same patch.
  defp collect(m, {:ok, acc, removed, added, c}, patch_version) do
    case mutation(c, m, patch_version) do
      {:ok, %Mutation{operation: :remove} = mut, c2} ->
        added = Enum.reject(added, fn {i, _} -> i == mut.index_mac end)
        {:cont, {:ok, [mut | acc], [mut.index_mac | removed], added, c2}}

      {:ok, mut, c2} ->
        {:cont, {:ok, [mut | acc], removed, added ++ [{mut.index_mac, mut.value_mac}], c2}}

      {:error, _reason, _c} = err ->
        {:halt, err}
    end
  end

  defp mutation(ctx, %WAServerSync.SyncdMutation{operation: op, record: rec}, patch_version) do
    op = if op == :REMOVE, do: :remove, else: :set
    key_id = rec.keyID."ID"

    enc = %{operation: op, value_blob: rec.value.blob, index_mac: rec.index.blob, key_id: key_id}

    with {:ok, keys, ctx} <- keys(ctx, key_id),
         {:ok, dec} <- Decode.decode_mutation(enc, keys, ctx.validate?),
         {:ok, data} <- decode_data(dec.plaintext),
         :ok <- index_ok(ctx, data.index || "", rec.index.blob, keys),
         {:ok, index} <- Jason.decode(data.index || "[]") do
      {:ok,
       %Mutation{
         operation: op,
         index: index,
         action: data.value,
         version: data.version,
         index_mac: rec.index.blob,
         value_mac: dec.value_mac,
         key_id: key_id,
         patch_version: patch_version
       }, ctx}
    else
      {:error, reason, c} -> {:error, reason, c}
      {:error, reason} -> {:error, reason, ctx}
    end
  end

  defp index_ok(%{validate?: false}, _json, _mac, _keys), do: :ok
  defp index_ok(_ctx, json, mac, keys), do: Decode.verify_index_mac(json, mac, keys)

  defp decode_data(plain) do
    {:ok, WAWebProtobufSyncAction.SyncActionData.decode(plain)}
  rescue
    e -> {:error, {:proto_decode, Exception.message(e)}}
  end

  # --- Helpers ---------------------------------------------------------------------

  defp hash_inputs(mutations) do
    Enum.map(mutations, fn m ->
      %{
        operation: if(m.operation == :REMOVE, do: :remove, else: :set),
        value_mac: value_mac(m),
        index_mac: m.record.index.blob
      }
    end)
  end

  defp value_mac(%{record: %{value: %{blob: blob}}}) when byte_size(blob) >= 32,
    do: binary_part(blob, byte_size(blob) - 32, 32)

  defp key_id(%{keyID: %{ID: id}}), do: id
  defp key_id(_), do: nil

  # Expanded keys, cached per decode (Go's `keyCache`).
  defp keys(ctx, key_id) do
    case ctx.keys do
      %{^key_id => k} ->
        {:ok, k, ctx}

      _ ->
        case Store.get_key(ctx.jid, key_id) do
          {:ok, %{data: data}} ->
            k = Keys.expand(data)
            {:ok, k, %{ctx | keys: Map.put(ctx.keys, key_id, k)}}

          :not_found ->
            {:error, {:key_not_found, key_id}, ctx}
        end
    end
  end

  defp check(%{validate?: false}, _ok?, _reason), do: :ok
  defp check(_ctx, true, _reason), do: :ok
  defp check(_ctx, false, reason), do: {:error, reason}

  @doc "Every key id `list` needs that we do not hold: what to ask the phone for. Go's `GetMissingKeyIDs`."
  @spec missing_key_ids(String.t(), PatchList.t()) :: [binary()]
  def missing_key_ids(our_jid, %PatchList{} = list) do
    snap =
      if list.snapshot,
        do: [key_id(list.snapshot) | Enum.map(list.snapshot.records, & &1.keyID."ID")],
        else: []

    patches =
      Enum.flat_map(list.patches || [], fn p ->
        [key_id(p) | Enum.map(p.mutations, & &1.record.keyID."ID")]
      end)

    (snap ++ patches)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.filter(&(Store.get_key(our_jid, &1) == :not_found))
  end
end
