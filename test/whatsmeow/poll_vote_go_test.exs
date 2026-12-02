defmodule Whatsmeow.PollVoteGoTest do
  # The vote below was sealed by upstream Go (`DangerousInternals().EncryptMsgSecret`, harness
  # `tools/go_cross_check vote`) with the voter given as `201000000002:7@s.whatsapp.net`: Go
  # drops the device before deriving, so must we.
  use ExUnit.Case, async: false

  alias Whatsmeow.MsgSecret
  alias Whatsmeow.Signal.Store.DETS
  alias Whatsmeow.Types.{JID, Message}

  @secret Base.decode16!("000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f",
            case: :lower
          )
  @iv Base.decode16!("b9937775b8015a9e39f9b526", case: :lower)
  @payload Base.decode16!(
             "519bbd49df349cbdb13a1f1004ecf25ef3bc5f9e21c85dc3b4221b7612d445d82c8ef2d7f216757c3e541cca5a50e86686424b992805724ba0e04bb6796ea167dd4629cc3eb230641c546560b1c5051ef3c7e64a",
             case: :lower
           )
  @us "201000000001:3@s.whatsapp.net"
  @peer "201000000002@s.whatsapp.net"

  defp jid(s), do: elem(JID.parse(s), 1)

  defp update(key) do
    %WAWebProtobufsE2E.PollUpdateMessage{
      pollCreationMessageKey: key,
      vote: %WAWebProtobufsE2E.PollEncValue{encPayload: @payload, encIV: @iv}
    }
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "whatsmeow_poll_#{System.unique_integer([:positive])}")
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

  test "derive ignores the device: user:7@server and user@server give the same key" do
    assert MsgSecret.derive(:poll_vote, "201000000002:7@s.whatsapp.net", "P", @peer, @secret) ==
             MsgSecret.derive(:poll_vote, "201000000002@s.whatsapp.net", "P", @peer, @secret)
  end

  test "Go's sealed vote opens to Go's option hashes" do
    key = %WACommon.MessageKey{
      remoteJID: "201000000001@s.whatsapp.net",
      fromMe: false,
      ID: "3EB0POLL"
    }

    assert {:ok, hashes} =
             MsgSecret.decrypt_poll_vote(
               update(key),
               "201000000002:7@s.whatsapp.net",
               ["201000000001@s.whatsapp.net"],
               @secret
             )

    assert hashes == MsgSecret.hash_poll_options(["Yes", "Maybe"])
  end

  test "decrypt_vote: a peer's vote on our own poll, secret found under our JID (DETS store)" do
    :ok = MsgSecret.Store.put(@us, @peer, @us, "3EB0POLL", @secret)

    msg = %Message{
      from: jid(@peer),
      id: "VOTE1",
      chat: jid(@peer),
      sender: jid("201000000002:7@s.whatsapp.net"),
      raw: %WAWebProtobufsE2E.Message{
        pollUpdateMessage:
          update(%WACommon.MessageKey{
            remoteJID: "201000000001@s.whatsapp.net",
            fromMe: false,
            ID: "3EB0POLL"
          })
      }
    }

    assert {:ok, hashes} =
             MsgSecret.decrypt_vote(@us, ["201000000001@s.whatsapp.net", "99@lid"], msg)

    assert hashes == MsgSecret.hash_poll_options(["Yes", "Maybe"])
  end

  test "decrypt_vote without the poll's secret says so" do
    msg = %Message{
      id: "VOTE2",
      from: jid(@peer),
      chat: jid(@peer),
      sender: jid(@peer),
      raw: %WAWebProtobufsE2E.Message{
        pollUpdateMessage: update(%WACommon.MessageKey{remoteJID: @peer, ID: "NOPE"})
      }
    }

    assert {:error, :no_message_secret} = MsgSecret.decrypt_vote(@us, [], msg)
  end

  test "MsgSecret.Store files chat and sender without the device, as Go does" do
    :ok =
      MsgSecret.Store.put(@us, "132680784040127:23@lid", "132680784040127:23@lid", "D1", @secret)

    assert {:ok, @secret} =
             MsgSecret.Store.get(@us, "132680784040127@lid", "132680784040127@lid", "D1")
  end

  test "MsgSecret.Store keeps secrets in DETS (put_all + get)" do
    assert 1 == MsgSecret.Store.put_all(@us, [{"120363000000000001@g.us", @peer, "G1", @secret}])
    assert {:ok, @secret} = MsgSecret.Store.get(@us, "120363000000000001@g.us", @peer, "G1")
    assert :not_found = MsgSecret.Store.get(@us, "120363000000000001@g.us", @peer, "G2")
  end

  test "template quick reply: Go's TemplateButtonReplyMessage, 0-based index, threads as a reply" do
    msg =
      Whatsmeow.Content.template_reply("btn-2", "Second", 2)
      |> Whatsmeow.Content.reply(%{id: "TPL1", participant: @peer})

    assert %{selectedID: "btn-2", selectedDisplayText: "Second", selectedIndex: 1, contextInfo: ctx} =
             msg.templateButtonReplyMessage

    assert ctx.stanzaID == "TPL1" and ctx.participant == @peer
  end
end
