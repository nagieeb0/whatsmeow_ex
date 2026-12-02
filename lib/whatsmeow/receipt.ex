defmodule Whatsmeow.Receipt do
  @moduledoc """
  Receipt handling — delivery, read, played, server-error, inactive.

  Ports `whatsmeow-main/receipt.go`. The receive pipeline turns inbound
  `<receipt>` nodes into `Whatsmeow.Types.Events.Receipt` structs and
  publishes them on PubSub.
  """

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Types.{Events, JID}

  @doc """
  Decode a `<receipt>` node into a typed `Receipt` event for the given
  device.
  """
  @spec from_node(String.t(), Node.t()) :: Events.Receipt.t() | nil
  def from_node(device_id, %Node{tag: "receipt"} = node) do
    type =
      case Node.attr(node, "type") do
        nil -> :delivery
        "read" -> :read
        "read-self" -> :read
        "played" -> :played
        "server-error" -> :server_error
        "inactive" -> :inactive
        "sender" -> :sender
        "retry" -> :retry
        _ -> :delivery
      end

    ids =
      case Node.attr(node, "id") do
        nil -> Enum.map(Node.get_children(node, "item"), &Node.attr(&1, "id"))
        id -> [id]
      end

    %Events.Receipt{
      device_id: device_id,
      type: type,
      message_ids: Enum.reject(ids, &is_nil/1),
      from: parse_jid(Node.attr(node, "from")),
      participant: parse_jid(Node.attr(node, "participant")),
      recipient: optional_jid(Node.attr(node, "recipient")),
      retry: retry_meta(Node.get_child(node, "retry")),
      timestamp: DateTime.utc_now()
    }
  end

  def from_node(_device_id, _node), do: nil

  @doc """
  Build the `<ack>` reply WhatsApp expects for every inbound
  `<message>` / `<receipt>` / `<notification>`. Without this the server
  resends the same node indefinitely.

  Mirrors Go's `sendAck` (`whatsmeow-main/receipt.go`). The `class`
  attribute echoes the inbound tag; `to`, `participant`, and `recipient`
  echo the inbound `from` / `participant` / `recipient`.

  Pass an `error` >= 0 to signal a Nack — `0` means clean ack.
  """
  @spec build_ack(Node.t(), non_neg_integer()) :: Node.t()
  def build_ack(%Node{} = inbound, error \\ 0) do
    base_attrs = %{
      "class" => inbound.tag,
      "id" => Node.attr(inbound, "id"),
      "to" => Node.attr(inbound, "from")
    }

    attrs =
      base_attrs
      |> maybe_put("participant", Node.attr(inbound, "participant"))
      |> maybe_put("recipient", Node.attr(inbound, "recipient"))
      |> maybe_put("type", maybe_ack_type(inbound))
      |> maybe_put("error", if(error > 0, do: Integer.to_string(error), else: nil))

    Node.new("ack", drop_nils(attrs), nil)
  end

  @doc """
  Build an outbound `<receipt type="retry">` for an inbound `<message>` we
  couldn't decrypt.

  Asks the sender to re-derive and re-send. The `count` increments on each
  retry; after 5 the server treats the failure as terminal (Go's
  `sendRetryReceipt` mirrors this with the same `>= 5` cutoff).

  `opts`:

  * `:count`       — retry attempt number (1-indexed). Default `1`.
  * `:registration_id` — our own registration id (uint32). Defaults to `0`.
  * `:keys`        — optional `{identity_pub, signed_prekey_node, prekey_node,
                     device_identity_bytes}` 4-tuple. When provided, attaches
                     the `<keys>` child that lets the sender start a fresh
                     Signal session (forces identity-include path on
                     `count > 1` or `force_include_identity=true`).

  Resulting shape:

      <receipt id="<msg_id>" to="<from>" type="retry" participant="<optional>">
        <retry count="N" id="<msg_id>" t="<server_t>" v="1"/>
        <registration><registration_id_be32></registration>
        [<keys>...</keys>]?
      </receipt>

  Mirrors Go's `sendRetryReceipt` (`retry.go:465`). Pure builder — caller
  threads through `Whatsmeow.Session.send_node/2`.
  """
  @spec build_retry_receipt(Node.t(), keyword()) :: Node.t()
  def build_retry_receipt(%Node{tag: "message"} = msg, opts \\ []) do
    count = Keyword.get(opts, :count, 1)
    registration_id = Keyword.get(opts, :registration_id, 0)
    keys = Keyword.get(opts, :keys)

    msg_id = Node.attr(msg, "id")
    server_t = Node.attr(msg, "t")

    base_attrs = %{
      "id" => msg_id,
      "to" => Node.attr(msg, "from"),
      "type" => "retry"
    }

    attrs =
      base_attrs
      |> maybe_put("participant", Node.attr(msg, "participant"))
      |> maybe_put("recipient", Node.attr(msg, "recipient"))

    retry_attrs =
      %{
        "count" => Integer.to_string(count),
        "id" => msg_id,
        "v" => "1"
      }
      |> maybe_put("t", server_t)

    children = [
      Node.new("retry", retry_attrs, nil),
      Node.new("registration", %{}, <<registration_id::big-unsigned-32>>)
    ]

    children = if keys, do: children ++ [build_retry_keys_node(keys)], else: children

    Node.new("receipt", drop_nils(attrs), children)
  end

  defp build_retry_keys_node({identity_pub, signed_prekey_node, prekey_node, device_identity}) do
    Node.new("keys", %{}, [
      Node.new("type", %{}, <<0x05>>),
      Node.new("identity", %{}, identity_pub),
      prekey_node,
      signed_prekey_node,
      Node.new("device-identity", %{}, device_identity)
    ])
  end

  @doc """
  Build a `<receipt type="read">` for an inbound `<message>` — the
  WhatsApp protocol equivalent of "the user opened the chat".

  Sent AFTER `build_delivery_receipt` for messages whose chat is
  considered "currently open" by the client. The peer's WhatsApp app
  flips the message's tick from grey-double to blue-double when this
  arrives. Use sparingly — sending `read` for every inbound makes
  the chat look like the user is glued to it 24/7.

  Mirrors Go's `Client.MarkRead` outbound shape.
  """
  @spec build_read_receipt(Node.t()) :: Node.t()
  def build_read_receipt(%Node{tag: "message"} = msg) do
    base = %{
      "id" => Node.attr(msg, "id"),
      "to" => Node.attr(msg, "from"),
      "type" => "read"
    }

    attrs =
      base
      |> maybe_put("participant", Node.attr(msg, "participant"))
      |> maybe_put("recipient", Node.attr(msg, "recipient"))
      |> Map.put("t", Integer.to_string(System.os_time(:second)))

    Node.new("receipt", drop_nils(attrs), nil)
  end

  @doc """
  Build the `<receipt>` that marks `ids` in `chat` as read (blue ticks), sent by `sender`.

  The first id goes in `id`, the rest in `<list><item id/>`. `sender` is needed in
  groups (it becomes `participant`, non-AD); `nil` in a 1:1 chat. Opts: `:type`
  (`"read"` default; `"read-self"` marks it read on our devices only, which Go does
  when read receipts are off), `:timestamp` (unix seconds, default now).
  Mirrors Go's `Client.MarkRead` (`receipt.go:202`).
  """
  @spec build_mark_read([String.t(), ...], JID.t(), JID.t() | nil, keyword()) :: Node.t()
  def build_mark_read([first | rest], %JID{} = chat, sender, opts \\ []) do
    attrs = %{
      "id" => first,
      "type" => Keyword.get(opts, :type, "read"),
      "to" => chat,
      "t" =>
        Integer.to_string(Keyword.get_lazy(opts, :timestamp, fn -> System.os_time(:second) end))
    }

    attrs =
      if sender && chat.server not in ["s.whatsapp.net", "lid", "msgr"],
        do: Map.put(attrs, "participant", JID.to_non_ad(sender)),
        else: attrs

    content =
      if rest == [],
        do: nil,
        else: [Node.new("list", %{}, Enum.map(rest, &Node.new("item", %{"id" => &1}, nil)))]

    Node.new("receipt", attrs, content)
  end

  @doc """
  Build a delivery `<receipt>` for an inbound `<message>` — what the Go
  client sends after a successful decrypt to confirm receipt.

  Resulting shape:

      <receipt id="<msg_id>" to="<from>" participant="<optional>" />
  """
  # `from_me?: true` (a message our own phone or other device sent) makes it `type="sender"`, or
  # `"peer_msg"` for a `type="peer_msg"` stanza, as Go's `sendMessageReceipt` (`receipt.go:284`).
  @spec build_delivery_receipt(Node.t(), keyword()) :: Node.t()
  def build_delivery_receipt(%Node{tag: "message"} = msg, opts \\ []) do
    base = %{
      "id" => Node.attr(msg, "id"),
      "to" => Node.attr(msg, "from")
    }

    type =
      cond do
        not Keyword.get(opts, :from_me?, false) -> nil
        Node.attr(msg, "type") == "peer_msg" -> "peer_msg"
        true -> "sender"
      end

    attrs =
      base
      |> maybe_put("participant", Node.attr(msg, "participant"))
      |> maybe_put("recipient", Node.attr(msg, "recipient"))
      |> maybe_put("type", type)

    Node.new("receipt", drop_nils(attrs), nil)
  end

  # Go's sendAck echoes `type` for everything but a <message>. Without it the server
  # does not match the ack to a read receipt or a typed notification: it resends them on
  # every connect, ends the stream with `<stream:error><ack/>` about every 50 minutes, and
  # in the end removes the device (401 device_removed).
  defp maybe_ack_type(%Node{tag: "message"}), do: nil
  defp maybe_ack_type(node), do: Node.attr(node, "type")

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)

  defp drop_nils(map), do: Map.reject(map, fn {_, v} -> is_nil(v) end)

  defp retry_meta(%Node{} = r), do: %{t: Node.attr(r, "t"), count: Node.attr(r, "count")}
  defp retry_meta(_), do: nil

  defp optional_jid(nil), do: nil
  defp optional_jid(%JID{} = j), do: j

  defp optional_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, j} -> j
      _ -> nil
    end
  end

  defp parse_jid(nil), do: %JID{server: ""}
  defp parse_jid(s) when is_binary(s), do: JID.parse!(s)
  defp parse_jid(%JID{} = j), do: j
end
