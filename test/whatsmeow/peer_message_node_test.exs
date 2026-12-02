defmodule Whatsmeow.PeerMessageNodeTest do
  # Go's `preparePeerMessageNode` (send.go:1052-1104): one envelope for our primary phone,
  # `<meta appdata="default"/>` first, `push_priority` by request type.
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Send
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID

  defp to, do: %JID{user: "201000000001", server: "s.whatsapp.net"}

  defp device,
    do: %Device{
      adv_details: "d",
      adv_account_sig: "s",
      adv_account_sig_key: "k",
      adv_device_sig: "v"
    }

  test "app-state key request: category=peer, push_priority=high, meta then a single enc" do
    msg = Whatsmeow.AppState.build_key_request(["k1"])
    node = Send.build_peer_message_node(to(), "P1", msg, "ENV", "msg", device())

    assert node.attrs == %{
             "id" => "P1",
             "type" => "text",
             "category" => "peer",
             "to" => to(),
             "push_priority" => "high"
           }

    assert [
             %Node{tag: "meta", attrs: %{"appdata" => "default"}},
             %Node{tag: "enc", attrs: %{"v" => "2", "type" => "msg"}, content: "ENV"}
           ] =
             node.content
  end

  test "on-demand history: high_force and privacy_sensitive" do
    msg =
      Whatsmeow.HistorySync.build_on_demand_request(
        %{chat: to(), id: "X", from_me?: false, timestamp: 1},
        10
      )

    node = Send.build_peer_message_node(to(), "P2", msg, "ENV", "msg", device())
    assert %{"push_priority" => "high_force", "privacy_sensitive" => "1"} = node.attrs
  end

  test "first contact (pkmsg) carries our device identity; no participants node ever" do
    node =
      Send.build_peer_message_node(
        to(),
        "P3",
        %WAWebProtobufsE2E.Message{},
        "ENV",
        "pkmsg",
        device()
      )

    assert Enum.map(node.content, & &1.tag) == ["meta", "enc", "device-identity"]
    refute Map.has_key?(node.attrs, "push_priority")
  end
end
