defmodule Whatsmeow.AppState.PatchesTest do
  # The fixture was made by upstream Go whatsmeow (`appstate.Processor.EncodePatch` and a
  # hand-built snapshot, decoded by Go's own `DecodePatches`), so these tests pin our decoder to
  # Go's bytes, not to our own encoder. Regenerate: the `gox gen` harness in the parity PR.
  use ExUnit.Case, async: false

  alias Whatsmeow.AppState.{Actions, Encode, Hash, Keys, Patches, Store}
  alias Whatsmeow.AppState.Sync.PatchList
  alias Whatsmeow.Signal.Store.DETS
  alias Whatsmeow.Types.JID

  @fixture "test/fixtures/app_state/go_regular_high.json" |> File.read!() |> Jason.decode!()
  @jid "201000000009:3@s.whatsapp.net"

  setup do
    dir = Path.join(System.tmp_dir!(), "whatsmeow_app_state_#{System.unique_integer([:positive])}")
    Application.put_env(:whatsmeow_ex, :signal_store_dir, dir)
    Application.put_env(:whatsmeow_ex, :signal_store, DETS)
    DETS.close()

    on_exit(fn ->
      DETS.close()
      Application.delete_env(:whatsmeow_ex, :signal_store)
      Application.delete_env(:whatsmeow_ex, :signal_store_dir)
      File.rm_rf(dir)
    end)

    :ok = Store.put_key(@jid, key_id(), %{data: key_data(), fingerprint: <<>>, timestamp: 1})
    :ok
  end

  defp hex(s), do: Base.decode16!(s, case: :lower)
  defp key_id, do: hex(@fixture["key_id"])
  defp key_data, do: hex(@fixture["key_data"])
  defp name, do: @fixture["name"]
  defp patches, do: Enum.map(@fixture["patches"], &WAServerSync.SyncdPatch.decode(hex(&1)))

  describe "decode/4 on Go's patches" do
    test "reaches Go's version and LTHash, with Go's mutations in order" do
      list = %PatchList{name: name(), patches: patches()}
      assert {:ok, muts, %Hash{version: 2, hash: hash}} = Patches.decode(@jid, list, Hash.new())

      assert hash == hex(@fixture["patches_decoded"]["hash"])

      assert Enum.map(muts, & &1.index) ==
               Enum.map(@fixture["patches_decoded"]["mutations"], & &1["index"])

      [mute, star, unmute] = muts
      assert %{muted: true, muteEndTimestamp: 1_767_225_600_000} = mute.action.muteAction
      assert star.action.starAction.starred == true
      assert unmute.action.muteAction.muted == false
      assert mute.version == 2 and mute.operation == :set
    end

    test "stores version + hash, and keeps only the live value MAC for the re-set index" do
      {:ok, [mute1, _star, mute2], st} =
        Patches.decode(@jid, %PatchList{name: name(), patches: patches()}, Hash.new())

      assert Store.get_version(@jid, name()) == st
      assert mute1.index_mac == mute2.index_mac
      assert Store.get_mutation_mac(@jid, name(), mute2.index_mac) == mute2.value_mac
    end

    test "patch by patch gives the same result as all at once (state carried through the store)" do
      [p1, p2] = patches()
      {:ok, _, st1} = Patches.decode(@jid, %PatchList{name: name(), patches: [p1]}, Hash.new())
      {:ok, [_unmute], st2} = Patches.decode(@jid, %PatchList{name: name(), patches: [p2]}, st1)
      assert st2.hash == hex(@fixture["patches_decoded"]["hash"])
    end

    test "a flipped patch MAC is refused" do
      [p1 | _] = patches()
      <<b, rest::binary>> = p1.patchMAC
      bad = %{p1 | patchMAC: <<Bitwise.bxor(b, 1), rest::binary>>}

      assert {:error, :mismatching_patch_mac, _} =
               Patches.decode(@jid, %PatchList{name: name(), patches: [bad]}, Hash.new())
    end

    test "an unknown key is reported with its id, and listed by missing_key_ids/2" do
      list = %PatchList{name: name(), patches: patches()}

      assert {:error, {:key_not_found, id}, _} =
               Patches.decode("someone-else@s.whatsapp.net", list, Hash.new())

      assert id == key_id()
      assert Patches.missing_key_ids("someone-else@s.whatsapp.net", list) == [key_id()]
      assert Patches.missing_key_ids(@jid, list) == []
    end
  end

  describe "decode/4 on Go's snapshot" do
    test "same LTHash as the patches, two live records" do
      ss = WAServerSync.SyncdSnapshot.decode(hex(@fixture["snapshot"]))

      assert {:ok, muts, %Hash{version: 2, hash: hash}} =
               Patches.decode(@jid, %PatchList{name: name(), snapshot: ss}, Hash.new())

      assert hash == hex(@fixture["snapshot_decoded"]["hash"])

      assert Enum.map(muts, & &1.index) ==
               Enum.map(@fixture["snapshot_decoded"]["mutations"], & &1["index"])
    end
  end

  describe "Encode.build_syncd_patch/7" do
    test "what we encode decodes back, MACs checked, on top of Go's state" do
      {:ok, _, st} = Patches.decode(@jid, %PatchList{name: name(), patches: patches()}, Hash.new())
      {:ok, chat} = JID.parse("201000000001@s.whatsapp.net")
      %{name: "regular_high", mutations: muts} = Actions.mute(chat, :forever)

      prev = fn im, _ -> Store.get_mutation_mac(@jid, name(), im) end

      {bytes, new_state} =
        Encode.build_syncd_patch(muts, Keys.expand(key_data()), key_id(), st, name(), 1, prev)

      patch = %{
        WAServerSync.SyncdPatch.decode(bytes)
        | version: %WAServerSync.SyncdVersion{version: 3}
      }

      assert {:ok, [m], decoded} =
               Patches.decode(@jid, %PatchList{name: name(), patches: [patch]}, st)

      assert decoded == new_state
      assert m.index == ["mute", "201000000001@s.whatsapp.net"]
      assert %{muted: true, muteEndTimestamp: -1} = m.action.muteAction
    end
  end
end
