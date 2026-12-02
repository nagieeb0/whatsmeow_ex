defmodule Whatsmeow.PeerDataTest do
  # On-demand history (Go `BuildHistorySyncRequest`), the placeholder-resend answer
  # (Go `handlePlaceholderResendResponse` → `ParseWebMessage`), and receipts for our own messages
  # (Go `sendMessageReceipt`).
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.{HistorySync, MessageInfo, Receipt}
  alias Whatsmeow.Signal.MessageBuilder
  alias Whatsmeow.Types.JID

  defp jid(s), do: elem(JID.parse(s), 1)

  test "on-demand history request: Go's PeerDataOperationRequest, timestamp in seconds" do
    msg =
      HistorySync.build_on_demand_request(
        %{
          chat: jid("201000000001@s.whatsapp.net"),
          id: "3EB0OLD",
          from_me?: false,
          timestamp: 1_764_633_600
        },
        25
      )

    assert msg.protocolMessage.type == :PEER_DATA_OPERATION_REQUEST_MESSAGE
    req = msg.protocolMessage.peerDataOperationRequestMessage
    assert req.peerDataOperationRequestType == :HISTORY_SYNC_ON_DEMAND

    assert %{
             chatJID: "201000000001@s.whatsapp.net",
             oldestMsgID: "3EB0OLD",
             oldestMsgFromMe: false,
             onDemandMsgCount: 25,
             oldestMsgTimestampMS: 1_764_633_600
           } = req.historySyncOnDemandRequest
  end

  test "a resent WebMessageInfo becomes a normal message (group, with its sender)" do
    wmi = %WAWebProtobufsWeb.WebMessageInfo{
      key: %WACommon.MessageKey{
        remoteJID: "120363000000000001@g.us",
        fromMe: false,
        ID: "3EB0LOST",
        participant: "201000000002@s.whatsapp.net"
      },
      message: %WAWebProtobufsE2E.Message{conversation: "back again"},
      messageTimestamp: 1_764_633_600,
      pushName: "Sara"
    }

    bytes = wmi |> WAWebProtobufsWeb.WebMessageInfo.encode() |> IO.iodata_to_binary()
    decoded = WAWebProtobufsWeb.WebMessageInfo.decode(bytes)

    assert {:ok, %MessageInfo{} = info} = MessageInfo.from_web_message(decoded)
    assert info.id == "3EB0LOST" and info.is_group? and not info.is_from_me?
    assert info.participant == jid("201000000002@s.whatsapp.net")
    assert info.push_name == "Sara"
    assert DateTime.to_unix(info.timestamp) == 1_764_633_600

    plain = decoded.message |> WAWebProtobufsE2E.Message.encode() |> IO.iodata_to_binary()
    assert {:ok, typed, []} = MessageBuilder.from_plaintext(plain, info)
    assert typed.body == "back again"
    assert typed.sender == jid("201000000002@s.whatsapp.net")
  end

  test "from_web_message refuses a key without an id" do
    wmi = %WAWebProtobufsWeb.WebMessageInfo{
      key: %WACommon.MessageKey{remoteJID: "1@s.whatsapp.net"}
    }

    assert {:error, :bad_web_message} = MessageInfo.from_web_message(wmi)
  end

  describe "delivery receipt type" do
    setup do
      %{
        msg:
          Node.new(
            "message",
            %{"id" => "M", "from" => "201000000009@s.whatsapp.net", "type" => "text"},
            []
          )
      }
    end

    test "someone else's message: no type", %{msg: msg} do
      refute Map.has_key?(Receipt.build_delivery_receipt(msg).attrs, "type")
    end

    test "our own message: type=sender", %{msg: msg} do
      assert Receipt.build_delivery_receipt(msg, from_me?: true).attrs["type"] == "sender"
    end

    test "our own peer message: type=peer_msg" do
      msg =
        Node.new("message", %{"id" => "M", "from" => "2@s.whatsapp.net", "type" => "peer_msg"}, [])

      assert Receipt.build_delivery_receipt(msg, from_me?: true).attrs["type"] == "peer_msg"
    end
  end
end
