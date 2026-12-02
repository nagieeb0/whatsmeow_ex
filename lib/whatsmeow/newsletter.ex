defmodule Whatsmeow.Newsletter do
  @moduledoc "WhatsApp Channel (newsletter) operations: live updates, reactions, views, and the `w:mex` metadata queries (Go newsletter.go)."

  alias Jason.OrderedObject
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.IQ
  alias Whatsmeow.Mex
  alias Whatsmeow.Profile.PictureInfo
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID
  alias Whatsmeow.Types.Newsletter, as: Metadata
  alias Whatsmeow.Types.Newsletter.Message
  alias Whatsmeow.Types.Newsletter.Text
  alias Whatsmeow.Types.Newsletter.ThreadMeta
  alias Whatsmeow.Types.Newsletter.ViewerMeta

  require Logger

  @namespace "newsletter"
  @default_timeout 30_000

  # newsletter.go:113-127, the web-client query ids. Go swaps in the desktop ids
  # (newsletter.go:141 `convertQueryID`) only without `WebInfo` in the client
  # payload; ours always carries it (`Whatsmeow.ClientPayload`).
  @query_fetch_newsletter "6563316087068696"
  @query_subscribed_newsletters "6388546374527196"
  @mutation_mute_newsletter "6274038279359549"
  @mutation_unmute_newsletter "6068417879924485"
  @mutation_create_newsletter "6234210096708695"
  @mutation_unfollow_newsletter "6392786840836363"
  @mutation_follow_newsletter "9926858900719341"

  # types/newsletter.go:21-99 enum values (lowercased by Go's UnmarshalText).
  @states %{"active" => :active, "suspended" => :suspended, "geosuspended" => :geosuspended}
  @verifications %{"verified" => :verified, "unverified" => :unverified}
  @reaction_modes %{"all" => :all, "basic" => :basic, "none" => :none, "blocklist" => :blocklist}
  @mutes %{"on" => :on, "off" => :off}
  @roles %{"subscriber" => :subscriber, "guest" => :guest, "admin" => :admin, "owner" => :owner}

  # user.go:32 `NewsletterLinkPrefix`.
  @link_prefix "https://whatsapp.com/channel/"

  # --- Builders --------------------------------------------------------------

  @doc """
  Build a `<iq xmlns="newsletter"><live_updates/></iq>` requesting live
  updates from a channel for the duration the server allows (usually a few
  minutes).

  Mirrors Go's `NewsletterSubscribeLiveUpdates` (`newsletter.go:28`).
  """
  @spec build_subscribe_live_updates_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_subscribe_live_updates_iq(channel_jid, opts \\ []) do
    {:ok, jid} = to_newsletter_jid(channel_jid)
    id = Keyword.get(opts, :id) || IQ.generate_id()

    Node.new(
      "iq",
      %{
        "id" => id,
        "to" => jid,
        "type" => "set",
        "xmlns" => @namespace
      },
      [Node.new("live_updates", %{}, nil)]
    )
  end

  @doc """
  Build a `<receipt type="view">` marking channel messages as viewed.

  `server_ids` are the integer server-side message ids (different shape
  from the standard `MessageID` string — they come from `<message>` attrs
  on inbound newsletter messages as `server_id="…"`).

  Mirrors Go's `NewsletterMarkViewed` (`newsletter.go:48`).
  """
  @spec build_mark_viewed_node(JID.t() | String.t(), [integer() | String.t()], keyword()) ::
          Node.t()
  def build_mark_viewed_node(channel_jid, server_ids, opts \\ []) when is_list(server_ids) do
    {:ok, jid} = to_newsletter_jid(channel_jid)
    id = Keyword.get(opts, :id) || IQ.generate_id()

    items =
      Enum.map(server_ids, fn server_id ->
        Node.new("item", %{"server_id" => to_string(server_id)}, nil)
      end)

    Node.new(
      "receipt",
      %{
        "to" => jid,
        "type" => "view",
        "id" => id
      },
      [Node.new("list", %{}, items)]
    )
  end

  @doc """
  Build a `<message type="reaction">` node sending (or removing) a reaction
  to a channel message identified by `server_id`.

  Passing an empty string for `reaction` removes a prior reaction (adds an
  `edit="7"` sender-revoke attr).

  Mirrors Go's `NewsletterSendReaction` (`newsletter.go:88`).
  """
  @spec build_send_reaction_node(
          JID.t() | String.t(),
          integer() | String.t(),
          String.t(),
          keyword()
        ) :: Node.t()
  def build_send_reaction_node(channel_jid, server_id, reaction, opts \\ [])
      when is_binary(reaction) do
    {:ok, jid} = to_newsletter_jid(channel_jid)
    msg_id = Keyword.get(opts, :message_id) || Whatsmeow.Send.generate_message_id()

    base_msg_attrs = %{
      "to" => jid,
      "id" => msg_id,
      "server_id" => to_string(server_id),
      "type" => "reaction"
    }

    msg_attrs =
      if reaction == "",
        do: Map.put(base_msg_attrs, "edit", "7"),
        else: base_msg_attrs

    reaction_attrs = if reaction == "", do: %{}, else: %{"code" => reaction}

    Node.new(
      "message",
      msg_attrs,
      [Node.new("reaction", reaction_attrs, nil)]
    )
  end

  # --- Live wrappers ---------------------------------------------------------

  @doc """
  Subscribe to live updates from `channel_jid`. Returns the subscription
  duration in seconds (the server limits to ~5-15 minutes per call).

  After the duration elapses, no more updates will arrive until you call
  `subscribe_live_updates/2` again.
  """
  @spec subscribe_live_updates(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def subscribe_live_updates(session, channel_jid, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    iq = build_subscribe_live_updates_iq(channel_jid, opts)

    with {:ok, resp} <- session |> Session.send_iq(iq, timeout) |> IQ.check(),
         %Node{} = lu <- Node.get_child(resp, "live_updates") do
      {:ok, to_int(Node.attr(lu, "duration")) || 0}
    else
      nil -> {:error, :missing_live_updates_node}
      err -> err
    end
  end

  @doc """
  Mark one or more channel messages as viewed.

  This bumps WhatsApp's per-message view counter; it's distinct from the
  per-device read marker (which is handled by `Whatsmeow.Receipt`).
  """
  @spec mark_viewed(
          pid() | String.t(),
          JID.t() | String.t(),
          [integer() | String.t()],
          keyword()
        ) :: :ok | {:error, term()}
  def mark_viewed(session, channel_jid, server_ids, opts \\ []) do
    node = build_mark_viewed_node(channel_jid, server_ids, opts)
    Session.send_node(session, node)
  end

  @doc """
  Send or remove a reaction to a channel message. Pass `""` to remove.
  """
  @spec send_reaction(
          pid() | String.t(),
          JID.t() | String.t(),
          integer() | String.t(),
          String.t(),
          keyword()
        ) :: :ok | {:error, term()}
  def send_reaction(session, channel_jid, server_id, reaction, opts \\ []) do
    node = build_send_reaction_node(channel_jid, server_id, reaction, opts)
    Session.send_node(session, node)
  end

  # --- MEX builders ----------------------------------------------------------

  # newsletter.go:249 `getNewsletterInfo` + :267 `GetNewsletterInfo`.
  @doc "Build the `w:mex` IQ fetching a channel's metadata by JID, with our viewer metadata."
  @spec build_get_info_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_info_iq(channel_jid, opts \\ []) do
    {:ok, jid} = to_newsletter_jid(channel_jid)
    build_fetch_iq(%{"key" => JID.to_string(jid), "type" => "JID"}, true, opts)
  end

  # newsletter.go:279 `GetNewsletterInfoWithInvite`: a full link or just its code.
  @doc "Build the `w:mex` IQ fetching a channel's metadata by invite link or code (no viewer metadata)."
  @spec build_get_info_with_invite_iq(String.t(), keyword()) :: Node.t()
  def build_get_info_with_invite_iq(key, opts \\ []) when is_binary(key) do
    build_fetch_iq(%{"key" => strip_link(key), "type" => "INVITE"}, false, opts)
  end

  # newsletter.go:291 `GetSubscribedNewsletters`: empty variables.
  @doc "Build the `w:mex` IQ listing every channel we follow."
  @spec build_get_subscribed_iq(keyword()) :: Node.t()
  def build_get_subscribed_iq(opts \\ []) do
    Mex.build_query_iq(@query_subscribed_newsletters, %{}, opts)
  end

  # newsletter.go:303-327 `CreateNewsletterParams` / `CreateNewsletter`: struct
  # field order, `description` and `picture` omitted when empty, picture base64.
  @doc "Build the `w:mex` IQ creating a channel; opts `:description`, `:picture` (JPEG bytes)."
  @spec build_create_iq(String.t(), keyword()) :: Node.t()
  def build_create_iq(name, opts \\ []) when is_binary(name) do
    params =
      [{"name", name}]
      |> append_present("description", Keyword.get(opts, :description))
      |> append_present("picture", encode_picture(Keyword.get(opts, :picture)))

    Mex.build_query_iq(
      @mutation_create_newsletter,
      %{"newsletter_input" => OrderedObject.new(params)},
      opts
    )
  end

  # newsletter.go:351 `NewsletterToggleMute`.
  @doc "Build the `w:mex` IQ muting (`true`) or unmuting (`false`) a channel."
  @spec build_toggle_mute_iq(JID.t() | String.t(), boolean(), keyword()) :: Node.t()
  def build_toggle_mute_iq(channel_jid, mute?, opts \\ []) when is_boolean(mute?) do
    query = if mute?, do: @mutation_mute_newsletter, else: @mutation_unmute_newsletter
    build_newsletter_id_iq(query, channel_jid, opts)
  end

  # newsletter.go:363 `FollowNewsletter`.
  @doc "Build the `w:mex` IQ following (joining) a channel."
  @spec build_follow_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_follow_iq(channel_jid, opts \\ []),
    do: build_newsletter_id_iq(@mutation_follow_newsletter, channel_jid, opts)

  # newsletter.go:371 `UnfollowNewsletter`.
  @doc "Build the `w:mex` IQ unfollowing (leaving) a channel."
  @spec build_unfollow_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_unfollow_iq(channel_jid, opts \\ []),
    do: build_newsletter_id_iq(@mutation_unfollow_newsletter, channel_jid, opts)

  # --- Direct-IQ builders ----------------------------------------------------

  # newsletter.go:334 `AcceptTOSNotice`; Go's example for channel creation: ("20601218", "5").
  @doc "Build the `tos` IQ accepting terms-of-service notice `id` at `stage`."
  @spec build_accept_tos_notice_iq(String.t(), String.t(), keyword()) :: Node.t()
  def build_accept_tos_notice_iq(notice_id, stage, opts \\ [])
      when is_binary(notice_id) and is_binary(stage) do
    Node.new(
      "iq",
      %{
        "id" => Keyword.get(opts, :id) || IQ.generate_id(),
        "xmlns" => "tos",
        "type" => "set",
        "to" => server_jid()
      },
      [Node.new("notice", %{"id" => notice_id, "stage" => stage}, nil)]
    )
  end

  # newsletter.go:384 `GetNewsletterMessages`: `count` / `before` only when non-zero.
  @doc "Build the `newsletter` IQ fetching a channel's messages; opts `:count`, `:before` (server id)."
  @spec build_get_messages_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_messages_iq(channel_jid, opts \\ []) do
    {:ok, jid} = to_newsletter_jid(channel_jid)

    attrs =
      %{"type" => "jid", "jid" => jid}
      |> put_nonzero("count", Keyword.get(opts, :count))
      |> put_nonzero("before", Keyword.get(opts, :before))

    newsletter_get_iq(server_jid(), [Node.new("messages", attrs, nil)], opts)
  end

  # newsletter.go:425 `GetNewsletterMessageUpdates`: sent to the channel itself.
  @doc "Build the `newsletter` IQ fetching view/reaction updates; opts `:count`, `:since` (DateTime or unix s), `:after`."
  @spec build_get_message_updates_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_message_updates_iq(channel_jid, opts \\ []) do
    {:ok, jid} = to_newsletter_jid(channel_jid)

    attrs =
      %{}
      |> put_nonzero("count", Keyword.get(opts, :count))
      |> put_nonzero("since", unix(Keyword.get(opts, :since)))
      |> put_nonzero("after", Keyword.get(opts, :after))

    newsletter_get_iq(jid, [Node.new("message_updates", attrs, nil)], opts)
  end

  # --- Parsers ---------------------------------------------------------------

  # types/newsletter.go:100-148 json tags; enums lowercased like Go's UnmarshalText.
  @doc "Parse a GraphQL `NewsletterMetadata` JSON object into `%Whatsmeow.Types.Newsletter{}` (`nil` stays `nil`)."
  @spec parse_metadata(map() | nil) :: {:ok, Metadata.t() | nil} | {:error, term()}
  def parse_metadata(nil), do: {:ok, nil}

  def parse_metadata(%{} = json) do
    with {:ok, jid} <- parse_newsletter_id(json["id"]),
         {:ok, thread} <- parse_thread_meta(json["thread_metadata"] || %{}) do
      {:ok,
       %Metadata{
         jid: jid,
         state: json |> get_in(["state", "type"]) |> enum(@states),
         thread_meta: thread,
         viewer_meta: parse_viewer_meta(json["viewer_metadata"])
       }}
    end
  end

  def parse_metadata(other), do: {:error, {:bad_newsletter_metadata, other}}

  @doc "Parse a `GetNewsletterMessages` reply (`<iq><messages>`) into `[%Message{}]`."
  @spec parse_messages_reply(Node.t()) :: {:ok, [Message.t()]} | {:error, term()}
  def parse_messages_reply(%Node{} = resp) do
    case Node.get_child(resp, "messages") do
      %Node{} = messages -> {:ok, parse_messages(messages)}
      nil -> {:error, {:missing_node, "messages"}}
    end
  end

  @doc "Parse a `GetNewsletterMessageUpdates` reply (`<iq><message_updates><messages>`) into `[%Message{}]`."
  @spec parse_message_updates_reply(Node.t()) :: {:ok, [Message.t()]} | {:error, term()}
  def parse_message_updates_reply(%Node{} = resp) do
    with %Node{} = updates <- Node.get_child(resp, "message_updates"),
         %Node{} = messages <- Node.get_child(updates, "messages") do
      {:ok, parse_messages(messages)}
    else
      nil -> {:error, {:missing_node, "messages"}}
    end
  end

  # notification.go:414 `handleNewsletterNotification`: `<live_updates>` holds the messages either
  # directly or under `<messages>`.
  @doc "Parse a `<notification type=\"newsletter\">` into `%{jid, timestamp, messages}`."
  @spec parse_live_update(Node.t()) :: %{
          jid: term(),
          timestamp: integer() | nil,
          messages: [Message.t()]
        }
  def parse_live_update(%Node{} = node) do
    live =
      Node.get_child(node, "live_updates") || %Node{tag: "live_updates", attrs: %{}, content: []}

    %{
      jid: Node.attr(node, "from"),
      timestamp: int(Node.attr(node, "t")),
      messages: parse_messages(Node.get_child(live, "messages") || live)
    }
  end

  @mex_kinds %{
    "xwa2_notify_newsletter_on_join" => :join,
    "xwa2_notify_newsletter_on_leave" => :leave,
    "xwa2_notify_newsletter_on_mute_change" => :mute_change,
    "xwa2_notify_newsletter_milestone" => :milestone,
    "xwa2_notify_account_reachout_timelock" => :reachout_timelock
  }

  # notification.go:443 `handleMexNotification`: each `<update op_name>` carries JSON
  # `{"data": {"xwa2_notify_…": {...}}}`; known keys become a kind, unknown ones are skipped.
  @doc "Parse a `<notification type=\"mex\">` into `[%{kind, data, op_name, timestamp}]`."
  @spec parse_mex_notification(Node.t()) :: [map()]
  def parse_mex_notification(%Node{} = node) do
    ts = int(Node.attr(node, "t"))

    for %Node{tag: "update", content: json} = up when is_binary(json) <- Node.children(node),
        {:ok, %{"data" => %{} = data}} <- [Jason.decode(json)],
        {key, kind} <- @mex_kinds,
        %{} = payload <- [data[key]] do
      %{kind: kind, data: payload, op_name: Node.attr(up, "op_name"), timestamp: ts}
    end
  end

  defp int(nil), do: nil
  defp int(n) when is_integer(n), do: n

  defp int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  # notification.go:369 `parseNewsletterMessages`: non-`<message>` children skipped,
  # an undecodable `<plaintext>` leaves `message: nil` (Go logs and continues).
  @doc "Parse the `<message>` children of a `<messages>` node into `[%Message{}]`."
  @spec parse_messages(Node.t()) :: [Message.t()]
  def parse_messages(%Node{} = node) do
    for %Node{tag: "message"} = child <- Node.children(node), do: parse_message(child)
  end

  # --- MEX live wrappers -----------------------------------------------------

  @doc "Fetch a followed channel's metadata. Mirrors Go's `GetNewsletterInfo` (newsletter.go:267)."
  @spec get_info(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, Metadata.t() | nil} | {:error, term()}
  def get_info(session, channel_jid, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid) do
      fetch(session, build_get_info_iq(jid, opts), "xwa2_newsletter", opts)
    end
  end

  @doc "Fetch a channel's metadata from an invite link or code. Mirrors Go's `GetNewsletterInfoWithInvite` (newsletter.go:279)."
  @spec get_info_with_invite(pid() | String.t(), String.t(), keyword()) ::
          {:ok, Metadata.t() | nil} | {:error, term()}
  def get_info_with_invite(session, key, opts \\ []) do
    fetch(session, build_get_info_with_invite_iq(key, opts), "xwa2_newsletter", opts)
  end

  @doc "List the channels we follow. Mirrors Go's `GetSubscribedNewsletters` (newsletter.go:291)."
  @spec get_subscribed(pid() | String.t(), keyword()) :: {:ok, [Metadata.t()]} | {:error, term()}
  def get_subscribed(session, opts \\ []) do
    with {:ok, data} <- mex(session, build_get_subscribed_iq(opts), opts) do
      data |> data_field("xwa2_newsletter_subscribed") |> List.wrap() |> parse_all()
    end
  end

  @doc "Create a channel (accept ToS notice 20601218 first). Mirrors Go's `CreateNewsletter` (newsletter.go:314)."
  @spec create(pid() | String.t(), String.t(), keyword()) ::
          {:ok, Metadata.t() | nil} | {:error, term()}
  def create(session, name, opts \\ []) do
    fetch(session, build_create_iq(name, opts), "xwa2_newsletter_create", opts)
  end

  @doc "Mute (`true`) or unmute (`false`) a channel. Mirrors Go's `NewsletterToggleMute` (newsletter.go:351)."
  @spec toggle_mute(pid() | String.t(), JID.t() | String.t(), boolean(), keyword()) ::
          :ok | {:error, term()}
  def toggle_mute(session, channel_jid, mute?, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid) do
      mex_ok(session, build_toggle_mute_iq(jid, mute?, opts), opts)
    end
  end

  @doc "Follow (join) a channel. Mirrors Go's `FollowNewsletter` (newsletter.go:363)."
  @spec follow(pid() | String.t(), JID.t() | String.t(), keyword()) :: :ok | {:error, term()}
  def follow(session, channel_jid, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid) do
      mex_ok(session, build_follow_iq(jid, opts), opts)
    end
  end

  @doc "Unfollow (leave) a channel. Mirrors Go's `UnfollowNewsletter` (newsletter.go:371)."
  @spec unfollow(pid() | String.t(), JID.t() | String.t(), keyword()) :: :ok | {:error, term()}
  def unfollow(session, channel_jid, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid) do
      mex_ok(session, build_unfollow_iq(jid, opts), opts)
    end
  end

  # --- Direct-IQ live wrappers -----------------------------------------------

  @doc "Accept a terms-of-service notice. Mirrors Go's `AcceptTOSNotice` (newsletter.go:334)."
  @spec accept_tos_notice(pid() | String.t(), String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def accept_tos_notice(session, notice_id, stage, opts \\ []) do
    iq = build_accept_tos_notice_iq(notice_id, stage, opts)

    with {:ok, _resp} <- request(session, iq, opts) do
      :ok
    end
  end

  @doc "Fetch a channel's messages, newest first page. Mirrors Go's `GetNewsletterMessages` (newsletter.go:384)."
  @spec get_messages(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, [Message.t()]} | {:error, term()}
  def get_messages(session, channel_jid, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid),
         {:ok, resp} <- request(session, build_get_messages_iq(jid, opts), opts) do
      parse_messages_reply(resp)
    end
  end

  @doc "Fetch view/reaction-count updates for a channel's messages. Mirrors Go's `GetNewsletterMessageUpdates` (newsletter.go:425)."
  @spec get_message_updates(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, [Message.t()]} | {:error, term()}
  def get_message_updates(session, channel_jid, opts \\ []) do
    with {:ok, jid} <- to_newsletter_jid(channel_jid),
         {:ok, resp} <- request(session, build_get_message_updates_iq(jid, opts), opts) do
      parse_message_updates_reply(resp)
    end
  end

  # --- MEX / parse helpers ---------------------------------------------------

  defp build_fetch_iq(input, viewer_meta?, opts) do
    Mex.build_query_iq(
      @query_fetch_newsletter,
      %{
        "fetch_creation_time" => true,
        "fetch_full_image" => true,
        "fetch_viewer_metadata" => viewer_meta?,
        "input" => input
      },
      opts
    )
  end

  defp build_newsletter_id_iq(query_id, channel_jid, opts) do
    {:ok, jid} = to_newsletter_jid(channel_jid)
    Mex.build_query_iq(query_id, %{"newsletter_id" => JID.to_string(jid)}, opts)
  end

  defp newsletter_get_iq(to, content, opts) do
    Node.new(
      "iq",
      %{
        "id" => Keyword.get(opts, :id) || IQ.generate_id(),
        "xmlns" => @namespace,
        "type" => "get",
        "to" => to
      },
      content
    )
  end

  defp request(session, iq, opts) do
    session
    |> Session.send_iq(iq, Keyword.get(opts, :timeout, @default_timeout))
    |> IQ.check()
  end

  defp mex(session, iq, opts) do
    with {:ok, resp} <- request(session, iq, opts), do: Mex.parse_result(resp)
  end

  defp mex_ok(session, iq, opts) do
    with {:ok, _data} <- mex(session, iq, opts), do: :ok
  end

  defp fetch(session, iq, field, opts) do
    with {:ok, data} <- mex(session, iq, opts), do: parse_metadata(data_field(data, field))
  end

  defp data_field(%{} = data, field), do: data[field]
  defp data_field(_data, _field), do: nil

  defp parse_all(items) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case parse_metadata(item) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, meta} -> {:cont, {:ok, [meta | acc]}}
        err -> {:halt, err}
      end
    end)
    |> then(fn
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end)
  end

  defp parse_newsletter_id(id) when is_binary(id) do
    case JID.parse(id) do
      {:ok, %JID{} = jid} -> {:ok, jid}
      _ -> {:error, {:bad_newsletter_id, id}}
    end
  end

  defp parse_newsletter_id(id), do: {:error, {:bad_newsletter_id, id}}

  defp parse_thread_meta(%{} = t) do
    with {:ok, created} <- unix_string(t["creation_time"], :second),
         {:ok, name} <- parse_text(t["name"]),
         {:ok, description} <- parse_text(t["description"]),
         {:ok, subscribers} <- count_string(t["subscribers_count"]) do
      {:ok,
       %ThreadMeta{
         creation_time: created,
         invite_code: t["invite"],
         name: name,
         description: description,
         subscriber_count: subscribers,
         verification: enum(t["verification"], @verifications),
         picture: parse_picture(t["picture"]),
         preview: parse_picture(t["preview"]),
         reaction_codes:
           t
           |> get_in(["settings", "reaction_codes", "value"])
           |> enum(@reaction_modes)
       }}
    end
  end

  defp parse_text(nil), do: {:ok, %Text{}}

  defp parse_text(%{} = text) do
    with {:ok, updated} <- unix_string(text["update_time"], :microsecond) do
      {:ok, %Text{text: text["text"], id: text["id"], update_time: updated}}
    end
  end

  defp parse_viewer_meta(%{} = v),
    do: %ViewerMeta{
      mute: enum(v["mute"], @mutes),
      role: enum(v["role"], @roles)
    }

  defp parse_viewer_meta(_), do: nil

  # types/user.go:63 `ProfilePictureInfo`: `hash` is []byte, so base64 in JSON.
  defp parse_picture(%{} = p) do
    %PictureInfo{
      url: p["url"],
      id: p["id"],
      type: p["type"],
      direct_path: p["direct_path"],
      hash: decode_base64(p["hash"])
    }
  end

  defp parse_picture(_), do: nil

  defp parse_message(%Node{} = node) do
    base = %Message{
      server_id: to_int(Node.attr(node, "server_id")),
      id: Node.attr(node, "id"),
      type: Node.attr(node, "type"),
      timestamp: unix_time(to_int(Node.attr(node, "t")))
    }

    Enum.reduce(Node.children(node), base, &message_child/2)
  end

  defp message_child(%Node{tag: "plaintext", content: bytes}, msg) when is_binary(bytes),
    do: %{msg | message: decode_e2e(bytes)}

  defp message_child(%Node{tag: "views_count"} = n, msg),
    do: %{msg | views_count: to_int(Node.attr(n, "count")) || 0}

  defp message_child(%Node{tag: "forwards_count"} = n, msg),
    do: %{msg | forwards_count: to_int(Node.attr(n, "count")) || 0}

  defp message_child(%Node{tag: "reactions"} = n, msg) do
    counts =
      Map.new(Node.children(n), fn r ->
        {Node.attr(r, "code"), to_int(Node.attr(r, "count")) || 0}
      end)

    %{msg | reaction_counts: counts}
  end

  defp message_child(_other, msg), do: msg

  # notification.go:391-395: a bad proto is logged and dropped, not fatal.
  defp decode_e2e(bytes) do
    WAWebProtobufsE2E.Message.decode(bytes)
  rescue
    # arch: Go logs and keeps the counters with `Message = nil`; one bad body is not fatal.
    e in Protobuf.DecodeError ->
      Logger.warning("[whatsmeow] failed to unmarshal newsletter message: #{Exception.message(e)}")
      nil
  end

  # jsontime UnixString / UnixMicroString: a decimal string, "" or "0" = unset.
  defp unix_string(nil, _unit), do: {:ok, nil}
  defp unix_string("", _unit), do: {:ok, nil}

  defp unix_string(s, unit) when is_binary(s) do
    case Integer.parse(s) do
      {0, ""} -> {:ok, nil}
      {n, ""} -> {:ok, DateTime.from_unix!(n, unit)}
      _ -> {:error, {:bad_time, s}}
    end
  end

  defp unix_string(other, _unit), do: {:error, {:bad_time, other}}

  # `subscribers_count,string`: Go requires a quoted integer.
  defp count_string(nil), do: {:ok, 0}
  defp count_string(n) when is_integer(n), do: {:ok, n}

  defp count_string(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> {:ok, n}
      _ -> {:error, {:bad_subscribers_count, s}}
    end
  end

  defp count_string(other), do: {:error, {:bad_subscribers_count, other}}

  # Known values become atoms from a fixed map; anything else stays a lowercased string.
  defp enum(nil, _known), do: nil

  defp enum(value, known) when is_binary(value) do
    lower = String.downcase(value)
    Map.get(known, lower, lower)
  end

  defp enum(_value, _known), do: nil

  defp unix_time(nil), do: nil
  defp unix_time(n), do: DateTime.from_unix!(n)

  defp unix(nil), do: nil
  defp unix(%DateTime{} = dt), do: DateTime.to_unix(dt)
  defp unix(n) when is_integer(n), do: n

  # user.go:35-50 `stripURLPrefix` / `stripQuery`: the query is cut only after a prefix.
  defp strip_link(@link_prefix <> rest) do
    case :binary.match(rest, "?") do
      {idx, _} when idx > 0 -> binary_part(rest, 0, idx)
      _ -> rest
    end
  end

  defp strip_link(key), do: key

  defp append_present(list, _key, nil), do: list
  defp append_present(list, _key, ""), do: list
  defp append_present(list, key, value), do: list ++ [{key, value}]

  defp encode_picture(nil), do: nil
  defp encode_picture(""), do: nil
  defp encode_picture(bytes) when is_binary(bytes), do: Base.encode64(bytes)

  defp put_nonzero(attrs, _key, nil), do: attrs
  defp put_nonzero(attrs, _key, 0), do: attrs
  defp put_nonzero(attrs, key, value), do: Map.put(attrs, key, to_string(value))

  defp decode_base64(nil), do: nil

  defp decode_base64(b64) when is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, bin} -> bin
      :error -> nil
    end
  end

  defp to_int(n) when is_integer(n), do: n

  defp to_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp to_int(_), do: nil

  defp server_jid, do: JID.new("", JID.default_user_server())

  # --- Helpers ---------------------------------------------------------------

  defp to_newsletter_jid(%JID{server: "newsletter"} = j), do: {:ok, j}

  defp to_newsletter_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, %JID{server: "newsletter"} = j} -> {:ok, j}
      {:ok, _} -> {:error, :not_a_newsletter_jid}
      err -> err
    end
  end

  defp to_newsletter_jid(_), do: {:error, :not_a_newsletter_jid}
end
