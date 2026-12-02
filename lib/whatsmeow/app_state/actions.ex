defmodule Whatsmeow.AppState.Actions do
  @moduledoc """
  Builders for the app-state patches a linked device may send: mute, pin, archive, mark read, star,
  delete chat, delete for me, push name, save contact. Each returns `%{name: collection, mutations:
  [%{index, version, value}]}` for `Whatsmeow.AppState.send_patch/3`.

  Ports Go's `appstate/encode.go` builders (index arrays, versions and collections verbatim) and
  wacli's `contact_save.go` / `send.go` for contact save and delete-for-me, which Go lacks.
  """

  alias WAWebProtobufSyncAction, as: SA
  alias Whatsmeow.Types.JID

  @type mutation :: %{index: [String.t()], version: integer(), value: SA.SyncActionValue.t()}
  @type patch :: %{name: String.t(), mutations: [mutation()]}

  @doc "Mute `chat` until `until_ms` (unix ms), forever (`:forever`), or unmute (`false`). Go `BuildMuteAbs`."
  @spec mute(JID.t(), integer() | :forever | false) :: patch()
  def mute(%JID{} = chat, until) do
    {muted, end_ts} =
      case until do
        false -> {false, nil}
        :forever -> {true, -1}
        ms when is_integer(ms) -> {true, ms}
      end

    one("regular_high", ["mute", s(chat)], 2, %SA.SyncActionValue{
      muteAction: %SA.MuteAction{muted: muted, muteEndTimestamp: end_ts}
    })
  end

  @doc "Pin or unpin `chat`. Go `BuildPin`."
  @spec pin(JID.t(), boolean()) :: patch()
  def pin(%JID{} = chat, pinned?),
    do: %{name: "regular_low", mutations: [pin_mutation(chat, pinned?)]}

  @doc "Archive or unarchive `chat`; archiving also unpins, as Go `BuildArchive` does."
  @spec archive(JID.t(), boolean(), keyword()) :: patch()
  def archive(%JID{} = chat, archived?, opts \\ []) do
    archive = %{
      index: ["archive", s(chat)],
      version: 3,
      value: %SA.SyncActionValue{
        archiveChatAction: %SA.ArchiveChatAction{archived: archived?, messageRange: range(opts)}
      }
    }

    extra = if archived?, do: [pin_mutation(chat, false)], else: []
    %{name: "regular_low", mutations: [archive | extra]}
  end

  @doc "Mark `chat` read (`true`) or unread (`false`). Go `BuildMarkChatAsRead`."
  @spec mark_chat_read(JID.t(), boolean(), keyword()) :: patch()
  def mark_chat_read(%JID{} = chat, read?, opts \\ []) do
    one("regular_low", ["markChatAsRead", s(chat)], 3, %SA.SyncActionValue{
      markChatAsReadAction: %SA.MarkChatAsReadAction{read: read?, messageRange: range(opts)}
    })
  end

  @doc "Star or unstar message `id` in `chat` sent by `sender`. Go `BuildStar`."
  @spec star(JID.t(), JID.t(), String.t(), boolean(), boolean()) :: patch()
  def star(%JID{} = chat, %JID{} = sender, id, from_me?, starred?) do
    sender_s = if chat.user == sender.user, do: "0", else: s(sender)

    one("regular_high", ["star", s(chat), id, bit(from_me?), sender_s], 2, %SA.SyncActionValue{
      starAction: %SA.StarAction{starred: starred?}
    })
  end

  @doc "Delete `chat` from the chat list (`delete_media?` drops its files too). Go `BuildDeleteChat`."
  @spec delete_chat(JID.t(), boolean(), keyword()) :: patch()
  def delete_chat(%JID{} = chat, delete_media?, opts \\ []) do
    one("regular_high", ["deleteChat", s(chat), bit(delete_media?)], 6, %SA.SyncActionValue{
      deleteChatAction: %SA.DeleteChatAction{messageRange: range(opts)}
    })
  end

  @doc "Delete one message on our devices only. wacli `buildDeleteForMePatch`; `msg` needs chat, id, from_me?, sender, timestamp_ms."
  @spec delete_for_me(map(), boolean()) :: patch()
  def delete_for_me(%{chat: %JID{} = chat, id: id, from_me?: from_me?} = msg, delete_media?) do
    sender =
      case msg[:sender] do
        %JID{user: u} = snd when not from_me? and u != chat.user -> s(snd)
        _ -> "0"
      end

    one(
      "regular_high",
      ["deleteMessageForMe", s(chat), id, bit(from_me?), sender],
      2,
      %SA.SyncActionValue{
        deleteMessageForMeAction: %SA.DeleteMessageForMeAction{
          deleteMedia: delete_media?,
          messageTimestamp: msg[:timestamp_ms]
        }
      }
    )
  end

  @doc "Set our own display name (push name). Go `BuildSettingPushName`."
  @spec push_name(String.t()) :: patch()
  def push_name(name) when is_binary(name) do
    one("critical_block", ["setting_pushName"], 1, %SA.SyncActionValue{
      pushNameSetting: %SA.PushNameSetting{name: name}
    })
  end

  @doc "Save or rename a contact in the address book. wacli `contact_save.go`; opts `:lid`, `:phonebook?`."
  @spec save_contact(JID.t(), String.t(), String.t(), keyword()) :: patch()
  def save_contact(%JID{} = pn, full_name, first_name, opts \\ []) do
    jid = s(pn)

    lid =
      case opts[:lid] do
        %JID{server: "lid", user: u} = l when u != "" -> s(l)
        _ -> nil
      end

    one("critical_unblock_low", ["contact", jid], 2, %SA.SyncActionValue{
      contactAction: %SA.ContactAction{
        fullName: full_name,
        firstName: first_name,
        pnJID: jid,
        lidJID: lid,
        saveOnPrimaryAddressbook: Keyword.get(opts, :phonebook?, true)
      }
    })
  end

  # --- helpers -------------------------------------------------------------------

  defp pin_mutation(chat, pinned?),
    do: %{
      index: ["pin_v1", s(chat)],
      version: 5,
      value: %SA.SyncActionValue{pinAction: %SA.PinAction{pinned: pinned?}}
    }

  defp one(name, index, version, value),
    do: %{name: name, mutations: [%{index: index, version: version, value: value}]}

  # Go `newMessageRange`: the last message's time (unix s, default now) and, if given, its key.
  defp range(opts) do
    ts = Keyword.get_lazy(opts, :last_message_ts, fn -> System.os_time(:second) end)

    msgs =
      case opts[:last_message_key] do
        %WACommon.MessageKey{} = key -> [%SA.SyncActionMessage{key: key, timestamp: ts}]
        _ -> []
      end

    %SA.SyncActionMessageRange{lastMessageTimestamp: ts, messages: msgs}
  end

  defp s(%JID{} = jid), do: jid |> JID.to_non_ad() |> JID.to_string()
  defp bit(true), do: "1"
  defp bit(false), do: "0"
end
