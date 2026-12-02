defmodule Whatsmeow.RetryAskerTest do
  # A 1:1 retry receipt has no `participant`; the parser fills in an empty JID, which must not be
  # mistaken for the device that asked (it was, so no 1:1 retry was ever answered).
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID

  defp receipt(attrs), do: Whatsmeow.Receipt.from_node("dev", Node.new("receipt", attrs, nil))

  test "1:1 retry: the parser's empty participant falls back to from" do
    r = receipt(%{"id" => "M", "type" => "retry", "from" => "184142562087139@lid"})
    assert %JID{user: ""} = r.participant
    assert Session.retry_asker(r) == JID.parse!("184142562087139@lid")
  end

  test "group retry: the participant is the device that asked" do
    r =
      receipt(%{
        "id" => "M",
        "type" => "retry",
        "from" => "120363000000000001@g.us",
        "participant" => "111:5@lid"
      })

    assert Session.retry_asker(r) == JID.parse!("111:5@lid")
  end
end
