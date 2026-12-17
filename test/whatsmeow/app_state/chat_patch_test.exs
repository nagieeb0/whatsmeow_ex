defmodule Whatsmeow.AppState.ChatPatchTest do
  @moduledoc "archive_chat/mark_chat_as_read build one patch: the chat's number, and its LID when known."
  use ExUnit.Case, async: true

  alias Whatsmeow.AppState
  alias Whatsmeow.Types.JID

  @pn JID.new("201000000000", "s.whatsapp.net")
  @lid JID.new("132680784040127", "lid")

  defp indexes(patch), do: Enum.map(patch.mutations, & &1.index)

  test "archive on a number alone: archive + unpin, regular_low" do
    patch = AppState.chat_patch(:archive, @pn, nil, true)

    assert patch.name == "regular_low"

    assert indexes(patch) == [
             ["archive", "201000000000@s.whatsapp.net"],
             ["pin_v1", "201000000000@s.whatsapp.net"]
           ]
  end

  test "a known LID gets the same mutations in the same patch" do
    patch = AppState.chat_patch(:archive, @pn, @lid, true)

    assert ["archive", "132680784040127@lid"] in indexes(patch)
    assert length(patch.mutations) == 4
  end

  test "mark read: one mutation per chat form" do
    patch = AppState.chat_patch(:read, @pn, @lid, true)

    assert indexes(patch) == [
             ["markChatAsRead", "201000000000@s.whatsapp.net"],
             ["markChatAsRead", "132680784040127@lid"]
           ]
  end
end
