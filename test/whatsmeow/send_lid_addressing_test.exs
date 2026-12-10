defmodule Whatsmeow.SendLidAddressingTest do
  @moduledoc "A phone-number DM is addressed to the contact's LID, as our LID (Go's `SendMessage`)."
  use ExUnit.Case, async: true

  alias Whatsmeow.Send
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID

  defp jid(s), do: s |> JID.parse() |> elem(1)

  @device %Device{jid: "201000000001:5@s.whatsapp.net", lid: "900000000001:5@lid"}
  @pn "201000000002@s.whatsapp.net" |> JID.parse() |> elem(1)
  @lid "900000000002@lid" |> JID.parse() |> elem(1)
  @own_pn "201000000001:5@s.whatsapp.net" |> JID.parse() |> elem(1)

  test "a phone-number peer with a known LID is sent to that LID, as our own LID device" do
    assert {peer, own} = Send.lid_addressing(@device, @pn, @own_pn, @lid)
    assert JID.to_string(peer) == "900000000002@lid"
    assert JID.to_string(own) == "900000000001:5@lid"
  end

  test "a device-suffixed LID still addresses the bare chat" do
    {peer, _own} = Send.lid_addressing(@device, @pn, @own_pn, jid("900000000002:3@lid"))
    assert JID.to_string(peer) == "900000000002@lid"
  end

  test "no LID from the server keeps the phone-number path" do
    assert Send.lid_addressing(@device, @pn, @own_pn, nil) == {@pn, @own_pn}
  end

  test "a device paired before its LID was stored keeps the phone-number path" do
    device = %Device{@device | lid: nil}
    assert Send.lid_addressing(device, @pn, @own_pn, @lid) == {@pn, @own_pn}
  end

  test "a peer already addressed by LID is left alone" do
    own_lid = jid("900000000001:5@lid")
    assert Send.lid_addressing(@device, @lid, own_lid, nil) == {@lid, own_lid}
  end
end
