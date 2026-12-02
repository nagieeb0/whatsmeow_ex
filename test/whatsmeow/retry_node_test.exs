defmodule Whatsmeow.RetryNodeTest do
  # Go's retry reply (retry.go:366-397): `to` = the device that asked, `recipient` = the chat when it
  # is one of ours, device_fanout=false, one <enc count>. The send-shaped node got a 400 live.
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Send
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID

  @device %Device{jid: "966511792082:23@s.whatsapp.net", lid: "132680784040127:23@lid"}
  @chat JID.parse!("201068010145@s.whatsapp.net")

  test "our own phone asks: to it, recipient = the chat, a single enc" do
    own_phone = JID.parse!("132680784040127@lid")
    node = Send.build_retry_message_node(own_phone, @chat, "M1", "ENV", "msg", @device, "text", nil)

    assert %{
             "to" => ^own_phone,
             "recipient" => @chat,
             "type" => "text",
             "id" => "M1",
             "device_fanout" => "false",
             "t" => _
           } =
             node.attrs

    assert [
             %Node{
               tag: "enc",
               attrs: %{"v" => "2", "type" => "msg", "count" => "1"},
               content: "ENV"
             }
           ] = node.content
  end

  test "a peer's device asks: no recipient; pkmsg carries our identity" do
    peer = JID.parse!("184142562087139:69@lid")

    node =
      Send.build_retry_message_node(
        peer,
        @chat,
        "M2",
        "ENV",
        "pkmsg",
        %{@device | adv_details: "d"},
        "text",
        nil
      )

    refute Map.has_key?(node.attrs, "recipient")
    assert node.attrs["to"] == peer
    assert Enum.map(node.content, & &1.tag) == ["enc", "device-identity"]
  end

  test "the receipt's <retry t count> and recipient are parsed" do
    node =
      Node.new(
        "receipt",
        %{
          "id" => "M3",
          "type" => "retry",
          "from" => "132680784040127@lid",
          "recipient" => "184142562087139@lid"
        },
        [
          Node.new("retry", %{"id" => "M3", "t" => "1796226120", "count" => "2", "v" => "1"}, nil)
        ]
      )

    r = Whatsmeow.Receipt.from_node("dev", node)
    assert r.retry == %{t: "1796226120", count: "2"}
    assert r.recipient == JID.parse!("184142562087139@lid")
  end

  test "the reply carries the original t, the real count and the receipt's recipient" do
    own_phone = JID.parse!("132680784040127@lid")
    lid_chat = JID.parse!("184142562087139@lid")
    meta = %{t: "1796226120", count: "2", recipient: lid_chat}

    node =
      Send.build_retry_message_node(
        own_phone,
        @chat,
        "M4",
        "ENV",
        "msg",
        @device,
        "poll",
        nil,
        meta
      )

    assert %{"t" => "1796226120", "recipient" => ^lid_chat} = node.attrs
    assert [%Node{tag: "enc", attrs: %{"count" => "2"}} | _] = node.content
  end
end
