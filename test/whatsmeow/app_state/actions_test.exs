defmodule Whatsmeow.AppState.ActionsTest do
  # Index arrays, versions and collections as Go's `appstate/encode.go` builders (and wacli's
  # contact_save.go / send.go) produce them.
  use ExUnit.Case, async: true

  alias Whatsmeow.AppState
  alias Whatsmeow.AppState.Actions
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Types.JID

  defp jid(s), do: elem(JID.parse(s), 1)

  @chat "201000000001@s.whatsapp.net"

  test "mute / pin / archive / mark read: Go's collection, index and version" do
    assert %{name: "regular_high", mutations: [%{index: ["mute", @chat], version: 2}]} =
             Actions.mute(jid(@chat), 5)

    assert %{name: "regular_low", mutations: [%{index: ["pin_v1", @chat], version: 5}]} =
             Actions.pin(jid(@chat), true)

    assert %{
             name: "regular_low",
             mutations: [%{index: ["archive", @chat], version: 3}, %{index: ["pin_v1", @chat]}]
           } =
             Actions.archive(jid(@chat), true, last_message_ts: 10)

    assert %{mutations: [%{index: ["archive", @chat]}]} = Actions.archive(jid(@chat), false)

    assert %{name: "regular_low", mutations: [%{index: ["markChatAsRead", @chat], version: 3}]} =
             Actions.mark_chat_read(jid(@chat), false)
  end

  test "mute values: forever is -1, unmute has no end" do
    assert %{muteAction: %{muted: true, muteEndTimestamp: -1}} =
             hd(Actions.mute(jid(@chat), :forever).mutations).value

    assert %{muteAction: %{muted: false, muteEndTimestamp: nil}} =
             hd(Actions.mute(jid(@chat), false).mutations).value
  end

  test "star: sender is \"0\" when it is the chat's own user" do
    other = jid("201000000002@s.whatsapp.net")

    assert ["star", @chat, "ID", "1", "0"] =
             hd(Actions.star(jid(@chat), jid(@chat), "ID", true, true).mutations).index

    assert ["star", @chat, "ID", "0", "201000000002@s.whatsapp.net"] =
             hd(Actions.star(jid(@chat), other, "ID", false, true).mutations).index
  end

  test "delete chat, delete for me, push name, contact" do
    assert %{name: "regular_high", mutations: [%{index: ["deleteChat", @chat, "1"], version: 6}]} =
             Actions.delete_chat(jid(@chat), true)

    msg = %{chat: jid(@chat), id: "M1", from_me?: true, sender: nil, timestamp_ms: 7}

    assert %{
             name: "regular_high",
             mutations: [%{index: ["deleteMessageForMe", @chat, "M1", "1", "0"], version: 2} = m]
           } = Actions.delete_for_me(msg, false)

    assert m.value.deleteMessageForMeAction.messageTimestamp == 7

    assert %{name: "critical_block", mutations: [%{index: ["setting_pushName"], version: 1}]} =
             Actions.push_name("Mo")

    assert %{
             name: "critical_unblock_low",
             mutations: [%{index: ["contact", @chat], version: 2, value: v}]
           } =
             Actions.save_contact(jid(@chat), "Full Name", "Full", lid: jid("123@lid"))

    assert %{
             fullName: "Full Name",
             firstName: "Full",
             pnJID: @chat,
             lidJID: "123@lid",
             saveOnPrimaryAddressbook: true
           } = v.contactAction
  end

  test "send IQ shape is Go's sendAppState" do
    iq = AppState.build_send_iq("regular_low", 7, "BYTES", id: "x")

    assert %{
             "xmlns" => "w:sync:app:state",
             "type" => "set",
             "to" => %Whatsmeow.Types.JID{user: "", server: "s.whatsapp.net"},
             "id" => "x"
           } =
             iq.attrs

    assert [
             %Node{
               tag: "sync",
               content: [
                 %Node{
                   tag: "collection",
                   attrs: attrs,
                   content: [%Node{tag: "patch", content: "BYTES"}]
                 }
               ]
             }
           ] = iq.content

    assert attrs == %{"name" => "regular_low", "version" => "7", "return_snapshot" => "false"}
  end

  test "key request is an APP_STATE_SYNC_KEY_REQUEST protocol message" do
    msg = AppState.build_key_request(["k1", "k2"])
    assert msg.protocolMessage.type == :APP_STATE_SYNC_KEY_REQUEST
    assert Enum.map(msg.protocolMessage.appStateSyncKeyRequest.keyIDs, & &1.keyID) == ["k1", "k2"]
  end
end
