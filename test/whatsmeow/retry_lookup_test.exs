defmodule Whatsmeow.RetryLookupTest do
  # Live: a retry from the recipient's LID device, or from our own phone, never matched the key
  # the message was filed under (the recipient's PN). Go falls back to the alternate address
  # (`retry.go:107-123`) and re-wraps our own copy as a DeviceSentMessage (`retry.go:266-277`).
  use ExUnit.Case, async: false

  alias Whatsmeow.Retry.RecentCache
  alias Whatsmeow.Send
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID

  @plain WAWebProtobufsE2E.Message.encode(%WAWebProtobufsE2E.Message{conversation: "hi"})
         |> IO.iodata_to_binary()
  @device %Device{jid: "966511792082:23@s.whatsapp.net", lid: "132680784040127:23@lid"}

  test "get_by_id finds a message filed under another address" do
    id = "3EB0TEST#{System.unique_integer([:positive])}"
    :ok = RecentCache.put("201068010145@s.whatsapp.net", id, @plain, "poll")
    assert :not_found = RecentCache.get("184142562087139@lid", id)

    assert {:ok, %{to_jid: "201068010145@s.whatsapp.net", msg_type: "poll"}} =
             RecentCache.get_by_id(id)

    assert :not_found = RecentCache.get_by_id("3EB0NOPE")
  end

  test "our own phone gets the DeviceSentMessage copy naming the chat" do
    chat = JID.parse!("201068010145@s.whatsapp.net")
    own_phone = JID.parse!("132680784040127@lid")
    payload = Send.retry_payload(@device, own_phone, chat, @plain, "text")

    assert %{
             deviceSentMessage: %{
               destinationJID: "201068010145@s.whatsapp.net",
               message: %{conversation: "hi"}
             }
           } =
             WAWebProtobufsE2E.Message.decode(payload)
  end

  test "the peer gets the message as sent; a peer message is never re-wrapped" do
    chat = JID.parse!("201068010145@s.whatsapp.net")
    peer_device = JID.parse!("184142562087139:69@lid")
    assert Send.retry_payload(@device, peer_device, chat, @plain, "text") == @plain

    own_phone = JID.parse!("132680784040127@lid")
    assert Send.retry_payload(@device, own_phone, own_phone, @plain, "peer") == @plain
  end
end
