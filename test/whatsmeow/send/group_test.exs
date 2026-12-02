defmodule Whatsmeow.Send.GroupTest do
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Send.Group
  alias Whatsmeow.Signal.GroupDecrypt
  alias Whatsmeow.Signal.GroupDecrypt
  alias Whatsmeow.Signal.GroupSession
  alias Whatsmeow.Signal.SenderKeyWire
  alias Whatsmeow.Types.JID

  describe "participant_list_hash_v2/1" do
    test "sorts JIDs lexicographically before hashing — order-independent" do
      {:ok, a} = JID.parse("1.0:0@s.whatsapp.net")
      {:ok, b} = JID.parse("2.0:1@s.whatsapp.net")
      {:ok, c} = JID.parse("3.0:2@s.whatsapp.net")

      assert Group.participant_list_hash_v2([a, b, c]) ==
               Group.participant_list_hash_v2([c, b, a])
    end

    test "format is \"2:\" <> base64-no-pad of 6 bytes" do
      {:ok, jid} = JID.parse("12345.0:0@s.whatsapp.net")
      h = Group.participant_list_hash_v2([jid])

      assert "2:" <> rest = h
      decoded = Base.decode64!(rest, padding: false)
      assert byte_size(decoded) == 6
    end

    test "different device sets produce different hashes" do
      {:ok, a} = JID.parse("1@s.whatsapp.net")
      {:ok, b} = JID.parse("2@s.whatsapp.net")
      refute Group.participant_list_hash_v2([a]) == Group.participant_list_hash_v2([a, b])
    end

    test "matches known fixture for empty list" do
      empty_hash = Group.participant_list_hash_v2([])
      assert "2:" <> _ = empty_hash
      # SHA256("") starts with bytes <0xE3, 0xB0, 0xC4, 0x42, 0x98, 0xFC, …>
      <<expected::binary-size(6), _::binary>> = :crypto.hash(:sha256, "")
      assert empty_hash == "2:" <> Base.encode64(expected, padding: false)
    end
  end

  describe "send_text/4 — input validation" do
    test "rejects non-group JIDs" do
      assert {:error, :invalid_group_jid} =
               Group.send_text(:fake_pid, "12345@s.whatsapp.net", "hi", participants: ["1@x"])
    end

    test "rejects when participants opt is empty" do
      assert {:error, :no_participants} =
               Group.send_text(:fake_pid, "12345@g.us", "hi", participants: [])
    end
  end

  # The node Go's `sendGroup` + `prepareMessageNode` build (send.go:813-823, 1194-1232).
  describe "build_message_node/1 — Go shape" do
    setup do
      {:ok, group} = JID.parse("120363000000000001@g.us")

      to =
        Node.new("to", %{"jid" => "1@lid"}, [Node.new("enc", %{"v" => "2", "type" => "msg"}, "x")])

      %{group: group, to: to}
    end

    defp node_for(ctx, message, extra \\ %{}) do
      Group.build_message_node(
        Map.merge(
          %{
            group: ctx.group,
            id: "ID1",
            phash: "2:abc",
            participants: [ctx.to],
            skmsg: "sk",
            message: message
          },
          extra
        )
      )
    end

    test "LID group: addressing_mode on the message, participants then skmsg", ctx do
      node =
        node_for(ctx, %WAWebProtobufsE2E.Message{conversation: "hi"}, %{addressing_mode: "lid"})

      assert node.tag == "message"

      assert node.attrs == %{
               "id" => "ID1",
               "type" => "text",
               "to" => ctx.group,
               "phash" => "2:abc",
               "addressing_mode" => "lid"
             }

      assert [
               %Node{tag: "participants"},
               %Node{tag: "enc", attrs: %{"v" => "2", "type" => "skmsg"} = enc}
             ] = node.content

      refute Map.has_key?(enc, "mediatype")
    end

    test "PN group carries no addressing_mode", ctx do
      refute Map.has_key?(
               node_for(ctx, %WAWebProtobufsE2E.Message{conversation: "hi"}).attrs,
               "addressing_mode"
             )
    end

    test "image: skmsg names the media type, message stays type=text", ctx do
      node =
        node_for(ctx, %WAWebProtobufsE2E.Message{imageMessage: %WAWebProtobufsE2E.ImageMessage{}})

      assert node.attrs["type"] == "text"
      assert %Node{attrs: %{"mediatype" => "image"}} = List.last(node.content)
    end

    test "voice note is ptt, gif video is gif", ctx do
      ptt =
        node_for(ctx, %WAWebProtobufsE2E.Message{
          audioMessage: %WAWebProtobufsE2E.AudioMessage{PTT: true}
        })

      gif =
        node_for(ctx, %WAWebProtobufsE2E.Message{
          videoMessage: %WAWebProtobufsE2E.VideoMessage{gifPlayback: true}
        })

      assert List.last(ptt.content).attrs["mediatype"] == "ptt"
      assert List.last(gif.content).attrs["mediatype"] == "gif"
    end

    test "poll: type=poll and <meta polltype=creation> before the skmsg", ctx do
      poll = Whatsmeow.Send.build_poll_creation("q", ["a", "b"], 1)
      node = node_for(ctx, poll)
      assert node.attrs["type"] == "poll"

      assert [
               %Node{tag: "participants"},
               %Node{tag: "meta", attrs: %{"polltype" => "creation"}},
               %Node{tag: "enc"}
             ] = node.content
    end

    test "reaction: type=reaction", ctx do
      {:ok, sender} = JID.parse("1@lid")
      reaction = Whatsmeow.Send.build_reaction(ctx.group, sender, "MSG", "👍")
      assert node_for(ctx, reaction).attrs["type"] == "reaction"
    end

    test "revoke: edit attribute on the message", ctx do
      {:ok, sender} = JID.parse("1@lid")
      revoke = Whatsmeow.Send.build_revoke(ctx.group, sender, "MSG")
      assert node_for(ctx, revoke).attrs["edit"] == Whatsmeow.Send.edit_attribute(revoke)
      assert node_for(ctx, revoke).attrs["edit"]
    end
  end

  describe "outbound GroupSession primitives" do
    test "GroupSession.new/1 has a signing_priv (required by encrypt_envelope)" do
      gs = GroupSession.new(0)
      assert is_binary(gs.signing_priv) and byte_size(gs.signing_priv) == 32
      assert is_binary(gs.signing_pub) and byte_size(gs.signing_pub) == 32
      assert is_binary(gs.chain_key) and byte_size(gs.chain_key) == 32
      assert gs.iteration == 0
    end

    test "encrypt → wire-decode the skmsg envelope cleanly" do
      gs = GroupSession.new(7)
      {envelope, _gs2} = GroupDecrypt.encrypt_envelope(gs, "hello group")

      assert {:ok, %{iteration: 0, id: 7}, _signed_input, sig} =
               SenderKeyWire.decode_sender_key_message(envelope)

      assert byte_size(sig) == 64
    end

    test "to_distribution → encode_sender_key_distribution_message has the 0x33 prefix" do
      gs = GroupSession.new(0)
      libsignal = GroupSession.to_distribution(gs)

      wire =
        SenderKeyWire.encode_sender_key_distribution_message(
          %Whatsmeow.Signal.SenderKeyWire.SenderKeyDistributionMessage{
            id: libsignal.id,
            iteration: libsignal.iteration,
            chainKey: libsignal.chainKey,
            signingKey: libsignal.signingKey
          }
        )

      assert <<0x33, _rest::binary>> = wire
    end
  end

  # Live: every group send crashed here (it was given device.jid, a string).
  describe "strip_own_and_hosted/2" do
    test "drops this device under its PN and LID names, keeps our other devices" do
      device = %Whatsmeow.Store.Schemas.Device{
        jid: "966511792082:23@s.whatsapp.net",
        lid: "132680784040127:23@lid"
      }

      devices =
        Enum.map(
          ~w(132680784040127:23@lid 132680784040127@lid 184142562087139:69@lid),
          &JID.parse!/1
        )

      assert Group.strip_own_and_hosted(devices, device) |> Enum.map(&JID.to_string/1) ==
               ["132680784040127@lid", "184142562087139:69@lid"]
    end
  end

  # Live: receivers seeded from our SKDM dropped the text it came with as a duplicate.
  describe "seal/2" do
    test "a receiver seeded from the SKDM chain decrypts the text sent with it, on a fresh and a used chain" do
      gs0 = GroupSession.new(5)
      {_first, gs1, _} = Group.seal(gs0, "earlier")

      for gs <- [gs0, gs1] do
        {envelope, _advanced, for_skdm} = Group.seal(gs, "hello group")
        {:ok, receiver} = GroupSession.from_distribution(GroupSession.to_distribution(for_skdm))

        assert {:ok, "hello group", _} =
                 Whatsmeow.Signal.GroupDecrypt.decrypt_envelope(envelope, receiver)
      end
    end
  end
end
