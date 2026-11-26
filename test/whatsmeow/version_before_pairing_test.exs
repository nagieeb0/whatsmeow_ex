defmodule Whatsmeow.VersionBeforePairingTest do
  @moduledoc """
  A device that has never paired sends a registration payload, and an outdated
  version there gets no pair code at all (2026-11-26: the relink timed out on a
  pin a month old). So a pairing handshake refreshes a pin older than a day
  first; a logged-in device's reconnect does not wait on the network.
  """
  use ExUnit.Case, async: false

  setup do: %{source: File.read!("lib/whatsmeow/session.ex")}

  test "the connect refreshes before the handshake", %{source: source} do
    [connect] = Regex.run(~r/defp do_connect\(.*?Handshake\.run/s, source)
    assert connect =~ "refresh_version_before_pairing(state)"
  end

  test "only for a device that has not paired, only when older than a day", %{source: source} do
    [fun] = Regex.run(~r/defp refresh_version_before_pairing.*?\n  end\n/s, source)
    assert fun =~ "not Whatsmeow.ClientPayload.paired?(device.jid)"
    assert fun =~ "WAVersion.ensure_fresh(max_age_ms: :timer.hours(24)"
  end

  test "on wherever the Refresher is, unless configured" do
    prev = Application.get_env(:whatsmeow_ex, Whatsmeow.WAVersion.Refresher)
    on_exit(fn -> Application.put_env(:whatsmeow_ex, Whatsmeow.WAVersion.Refresher, prev || []) end)

    # Tests run with the Refresher off: no pairing connect reaches the network.
    refute Keyword.get(prev || [], :enabled?, false)
  end
end
