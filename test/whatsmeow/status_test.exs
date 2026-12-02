defmodule Whatsmeow.StatusTest do
  # Go's `GetStatusPrivacy` (broadcast.go:92) and wacli's status text payload; the send itself is
  # the group pipeline (`Send.Group`) addressed to `status@broadcast`.
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Send.Group
  alias Whatsmeow.Status
  alias Whatsmeow.Types.JID

  test "privacy IQ: xmlns=status get with a bare <privacy/>" do
    iq = Status.build_get_privacy_iq(id: "p1")

    assert iq.attrs == %{
             "id" => "p1",
             "xmlns" => "status",
             "type" => "get",
             "to" => %Whatsmeow.Types.JID{user: "", server: "s.whatsapp.net"}
           }

    assert [%Node{tag: "privacy", content: nil}] = iq.content
  end

  test "privacy reply: default list first, users parsed" do
    reply =
      Node.new("iq", %{"type" => "result"}, [
        Node.new("privacy", %{}, [
          Node.new("list", %{"type" => "blacklist"}, [
            Node.new("user", %{"jid" => "201000000002@s.whatsapp.net"}, nil)
          ]),
          Node.new("list", %{"type" => "whitelist", "default" => "true"}, [
            Node.new("user", %{"jid" => "201000000003@s.whatsapp.net"}, nil)
          ])
        ])
      ])

    assert [%{type: "whitelist", default?: true, list: [w]}, %{type: "blacklist", list: [b]}] =
             Status.parse_privacy(reply)

    assert JID.to_string(w) == "201000000003@s.whatsapp.net"
    assert JID.to_string(b) == "201000000002@s.whatsapp.net"
  end

  test "privacy reply without lists means Go's default: contacts" do
    assert [%{type: "contacts", default?: true}] = Status.parse_privacy(Node.new("iq", %{}, []))
  end

  test "text status: ExtendedTextMessage with background and font" do
    msg = Status.text("hello", background: 0xFF1E6E4F, font: :SYSTEM_BOLD)

    assert %{text: "hello", backgroundArgb: 0xFF1E6E4F, font: :SYSTEM_BOLD} =
             msg.extendedTextMessage
  end

  test "a status goes out as Go's broadcast node: to status@broadcast, type=text, skmsg last" do
    {:ok, to} = JID.parse("status@broadcast")

    p =
      Node.new("to", %{"jid" => "1@s.whatsapp.net"}, [
        Node.new("enc", %{"v" => "2", "type" => "pkmsg"}, "x")
      ])

    node =
      Group.build_message_node(%{
        group: to,
        id: "S1",
        phash: "2:x",
        participants: [p],
        skmsg: "sk",
        message: Status.text("hi")
      })

    assert node.attrs == %{"id" => "S1", "type" => "text", "to" => to, "phash" => "2:x"}

    assert [%Node{tag: "participants"}, %Node{tag: "enc", attrs: %{"type" => "skmsg"}}] =
             node.content
  end

  test "send_message to status@broadcast without recipients is refused, not sent to a lookup" do
    assert {:error, :no_participants} =
             Group.send_message(:no_session, "status@broadcast", Status.text("x"), participants: [])
  end
end
