defmodule Whatsmeow.Signal.GroupFirstMessageTest do
  # A sender's first group message carries both its sender key (1:1 pkmsg/msg) and the text
  # (skmsg). Taking only the first envelope dropped the text: live, our group sends arrived empty.
  use ExUnit.Case, async: false

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.MessageInfo
  alias Whatsmeow.Signal.{Decrypt, GroupDecrypt, GroupSession}
  alias Whatsmeow.Signal.Store.{Adapter, DETS}
  alias Whatsmeow.Store.Schemas.Device
  alias Whatsmeow.Types.JID

  setup do
    dir =
      Path.join(System.tmp_dir!(), "whatsmeow_group_first_#{System.unique_integer([:positive])}")

    Application.put_env(:whatsmeow_ex, :signal_store_dir, dir)
    Application.put_env(:whatsmeow_ex, :signal_store, DETS)
    DETS.close()

    on_exit(fn ->
      DETS.close()
      Application.delete_env(:whatsmeow_ex, :signal_store)
      Application.delete_env(:whatsmeow_ex, :signal_store_dir)
      File.rm_rf(dir)
    end)
  end

  test "with a sender key already held, the skmsg text comes through even if the 1:1 part fails" do
    device = %Device{jid: "201068010145:73@s.whatsapp.net"}
    group = JID.parse!("120363432711947716@g.us")
    sender = JID.parse!("132680784040127:23@lid")

    sender_gs = GroupSession.new(9)
    {:ok, receiver_gs} = GroupSession.from_distribution(GroupSession.to_distribution(sender_gs))

    :ok =
      Adapter.save_sender_key(device.jid, JID.to_string(group), JID.to_string(sender), receiver_gs)

    plain =
      WAWebProtobufsE2E.Message.encode(%WAWebProtobufsE2E.Message{conversation: "hi group"})
      |> IO.iodata_to_binary()

    {skmsg, _} = GroupDecrypt.encrypt_envelope(sender_gs, plain)

    node =
      Node.new("message", %{"id" => "G1", "from" => group, "participant" => sender}, [
        Node.new("enc", %{"v" => "2", "type" => "msg"}, "not a signal envelope"),
        Node.new("enc", %{"v" => "2", "type" => "skmsg"}, skmsg)
      ])

    info = %MessageInfo{
      id: "G1",
      from: group,
      participant: sender,
      timestamp: DateTime.utc_now(),
      is_group?: true,
      is_from_me?: false
    }

    assert {:ok, %{plaintext: ^plain, enc_type: "skmsg"}} =
             Decrypt.decrypt_message_node(node, device, info)
  end

  test "a status (status@broadcast) skmsg decrypts with the broadcast chat as its key" do
    device = %Device{jid: "201068010145:73@s.whatsapp.net"}
    chat = JID.parse!("status@broadcast")
    sender = JID.parse!("132680784040127:23@lid")

    sender_gs = GroupSession.new(4)
    {:ok, receiver_gs} = GroupSession.from_distribution(GroupSession.to_distribution(sender_gs))

    :ok =
      Adapter.save_sender_key(device.jid, "status@broadcast", JID.to_string(sender), receiver_gs)

    plain =
      IO.iodata_to_binary(
        WAWebProtobufsE2E.Message.encode(%WAWebProtobufsE2E.Message{conversation: "a status"})
      )

    {skmsg, _} = GroupDecrypt.encrypt_envelope(sender_gs, plain)

    node =
      Node.new("message", %{"id" => "S1", "from" => chat, "participant" => sender}, [
        Node.new("enc", %{"v" => "2", "type" => "skmsg"}, skmsg)
      ])

    info = %MessageInfo{
      id: "S1",
      from: chat,
      participant: sender,
      timestamp: DateTime.utc_now(),
      is_group?: false,
      is_from_me?: false
    }

    assert {:ok, %{plaintext: ^plain}} = Decrypt.decrypt_message_node(node, device, info)
  end
end
