defmodule Whatsmeow.Group do
  @moduledoc """
  Group-chat IQs — create, modify, leave, query, participant management.

  Ports `whatsmeow-main/group.go`. Two layers:

  * **`build_*_iq/N`** — pure functions that produce `Whatsmeow.Binary.Node`
    structs. Test-friendly, no live session required.
  * **`create_group/3`, `leave_group/2`, …** — live wrappers that pipe the
    IQ through `Whatsmeow.Session.send_iq/2` and parse the response.

  Group IQs use the `xmlns="w:g2"` namespace. The `to` attr is either:

  * `s.whatsapp.net` (also reachable as the conceptual `@g.us`) for `create` /
    `leave` IQs that aren't bound to a specific group yet, or
  * the group JID for IQs that target an existing group (`query`, `subject`,
    `description`, participant changes).
  """

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.IQ
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID

  @namespace "w:g2"
  # Typed, as Go's `types.GroupServerJID` (see `Whatsmeow.IQ` on plain-string targets).
  @group_server_jid %Whatsmeow.Types.JID{user: "", server: "g.us"}
  @default_timeout 30_000
  # group.go:24 `InviteLinkPrefix`.
  @invite_link_prefix "https://chat.whatsapp.com/"

  defmodule Info do
    @moduledoc "Parsed `<group>` node from a `create` / `query` response."
    defstruct [
      :jid,
      :owner,
      :name,
      :name_set_at,
      :name_set_by,
      :topic,
      :topic_id,
      :topic_set_at,
      :topic_set_by,
      :creation,
      :participants,
      :is_announce?,
      :is_locked?,
      :is_ephemeral?,
      :disappearing_timer,
      :addressing_mode
    ]

    @type t :: %__MODULE__{
            jid: Whatsmeow.Types.JID.t() | nil,
            owner: Whatsmeow.Types.JID.t() | nil,
            name: String.t() | nil,
            name_set_at: integer() | nil,
            name_set_by: Whatsmeow.Types.JID.t() | nil,
            topic: String.t() | nil,
            topic_id: String.t() | nil,
            topic_set_at: integer() | nil,
            topic_set_by: Whatsmeow.Types.JID.t() | nil,
            creation: integer() | nil,
            participants: [map()],
            is_announce?: boolean(),
            is_locked?: boolean(),
            is_ephemeral?: boolean(),
            disappearing_timer: integer() | nil,
            addressing_mode: String.t() | nil
          }
  end

  # --- Builders --------------------------------------------------------------

  # Go's `CreateGroup` (`group.go:57-146`), child for child and in its order: participants,
  # `member_add_mode`, `locked`?, `announcement`?, `ephemeral` (expiration 0 when off: Go always
  # sends it), `membership_approval_mode`. Opts: `:announce?`, `:locked?`, `:ephemeral_seconds`,
  # `:join_approval?`, `:member_add_mode` ("all_member_add" | "admin_add"), `:create_key` (an old
  # `key` attribute Go no longer sends; only added if given). Leave our own JID out: the server adds
  # it. Not ported: Go's per-participant `<privacy>` token and LID `phone_number` (need a lookup).
  @doc "Build the `w:g2` `set` IQ that creates a group named `name` with `participants`."
  @spec build_create_iq(String.t(), [JID.t() | String.t()], keyword()) :: Node.t()
  def build_create_iq(name, participants, opts \\ []) when is_binary(name) do
    participant_nodes =
      Enum.map(participants, fn p ->
        {:ok, jid} = to_jid(p)
        Node.new("participant", %{"jid" => JID.to_non_ad(jid)}, nil)
      end)

    ephemeral =
      case Keyword.get(opts, :ephemeral_seconds) do
        n when is_integer(n) and n > 0 ->
          Node.new("ephemeral", %{"expiration" => Integer.to_string(n), "trigger" => "1"}, nil)

        _ ->
          Node.new("ephemeral", %{"expiration" => "0"}, nil)
      end

    approval = if Keyword.get(opts, :join_approval?, false), do: "on", else: "off"

    children =
      participant_nodes ++
        [Node.new("member_add_mode", %{}, Keyword.get(opts, :member_add_mode, "all_member_add"))] ++
        if(Keyword.get(opts, :locked?, false), do: [Node.new("locked", %{}, nil)], else: []) ++
        if(Keyword.get(opts, :announce?, false), do: [Node.new("announcement", %{}, nil)], else: []) ++
        [
          ephemeral,
          Node.new("membership_approval_mode", %{}, [
            Node.new("group_join", %{"state" => approval}, nil)
          ])
        ]

    attrs =
      %{}
      |> then(&if name != "", do: Map.put(&1, "subject", name), else: &1)
      |> then(&if k = opts[:create_key], do: Map.put(&1, "key", k), else: &1)

    group_iq(opts, @group_server_jid, "set", [Node.new("create", attrs, children)])
  end

  @doc "Build `<iq><leave><group id=jid/></leave></iq>` to leave a group."
  @spec build_leave_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_leave_iq(group_jid, opts \\ []) do
    {:ok, jid} = to_group_jid(group_jid)

    group_iq(opts, @group_server_jid, "set", [
      Node.new("leave", %{}, [Node.new("group", %{"id" => jid}, nil)])
    ])
  end

  @doc "Build `<iq><query .../></iq>` requesting group info."
  @spec build_get_info_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_info_iq(group_jid, opts \\ []) do
    {:ok, jid} = to_group_jid(group_jid)
    group_iq(opts, jid, "get", [Node.new("query", %{"request" => "interactive"}, nil)])
  end

  @doc "Build `<iq><subject>NAME</subject></iq>` setting the group's name."
  @spec build_set_name_iq(JID.t() | String.t(), String.t(), keyword()) :: Node.t()
  def build_set_name_iq(group_jid, name, opts \\ []) when is_binary(name) do
    {:ok, jid} = to_group_jid(group_jid)
    group_iq(opts, jid, "set", [Node.new("subject", %{}, name)])
  end

  @doc """
  Build `<iq><description ...><body>TOPIC</body></description></iq>` setting
  the group's topic.

  `opts[:previous_id]` — the prior topic id (returned by `get_group_info`);
  required when updating an existing topic.
  """
  @spec build_set_topic_iq(JID.t() | String.t(), String.t(), keyword()) :: Node.t()
  def build_set_topic_iq(group_jid, topic, opts \\ []) when is_binary(topic) do
    {:ok, jid} = to_group_jid(group_jid)
    desc_id = Keyword.get(opts, :description_id) || IQ.generate_id()
    prev_id = Keyword.get(opts, :previous_id)

    desc_attrs =
      %{"id" => desc_id}
      |> maybe_put("prev", prev_id)

    group_iq(opts, jid, "set", [
      Node.new("description", desc_attrs, [Node.new("body", %{}, topic)])
    ])
  end

  @doc """
  Build `<iq><action><participant jid=…/>…</action></iq>` where action is
  one of `:add` / `:remove` / `:promote` / `:demote`.
  """
  @spec build_update_participants_iq(
          JID.t() | String.t(),
          [JID.t() | String.t()],
          :add | :remove | :promote | :demote,
          keyword()
        ) :: Node.t()
  def build_update_participants_iq(group_jid, participants, action, opts \\ [])
      when action in [:add, :remove, :promote, :demote] do
    {:ok, jid} = to_group_jid(group_jid)

    children =
      Enum.map(participants, fn p ->
        {:ok, parsed} = to_jid(p)
        Node.new("participant", %{"jid" => JID.to_non_ad(parsed)}, nil)
      end)

    group_iq(opts, jid, "set", [Node.new(Atom.to_string(action), %{}, children)])
  end

  @doc "Build `<iq><invite/></iq>` requesting the group invite link."
  @spec build_get_invite_link_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_invite_link_iq(group_jid, opts \\ []) do
    {:ok, jid} = to_group_jid(group_jid)
    # Go `GetGroupInviteLink` (`group.go:426`): a reset is a `set` of the same bare `<invite/>`.
    # The `reset="true"` attribute on a `get` this sent before is not something the server reads.
    type = if Keyword.get(opts, :reset?, false), do: "set", else: "get"

    group_iq(opts, jid, type, [Node.new("invite", %{}, nil)])
  end

  @doc """
  Build `<iq><invite code=CODE/></iq>` joining a group via an invite link
  code (the path component of `https://chat.whatsapp.com/CODE`).
  """
  @spec build_join_via_invite_iq(String.t(), keyword()) :: Node.t()
  def build_join_via_invite_iq(code, opts \\ []) when is_binary(code) do
    # Go `JoinGroupWithLink` strips the link prefix (`stripURLPrefix`), so a pasted link works.
    code = code |> String.replace_prefix(@invite_link_prefix, "") |> String.split("?") |> hd()

    group_iq(opts, @group_server_jid, "set", [
      Node.new("invite", %{"code" => code}, nil)
    ])
  end

  @doc """
  Build `<iq xmlns=\"w:g2\" type=\"get\">` to list all joined groups.

  Returns under `<groups>`. Caller parses each `<group>` child via
  `parse_group_node/1`.
  """
  @spec build_get_joined_groups_iq(keyword()) :: Node.t()
  def build_get_joined_groups_iq(opts \\ []) do
    group_iq(opts, @group_server_jid, "get", [
      Node.new("participating", %{}, [
        Node.new("participants", %{}, nil),
        Node.new("description", %{}, nil)
      ])
    ])
  end

  # group.go:414 `SetGroupAnnounce`.
  @doc "Build the IQ turning announce-only mode (only admins send) on or off."
  @spec build_set_announce_iq(JID.t() | String.t(), boolean(), keyword()) :: Node.t()
  def build_set_announce_iq(group_jid, announce?, opts \\ []) when is_boolean(announce?) do
    {:ok, jid} = to_group_jid(group_jid)
    tag = if announce?, do: "announcement", else: "not_announcement"
    group_iq(opts, jid, "set", [Node.new(tag, %{}, nil)])
  end

  # group.go:404 `SetGroupLocked`.
  @doc "Build the IQ locking (only admins edit group info) or unlocking a group."
  @spec build_set_locked_iq(JID.t() | String.t(), boolean(), keyword()) :: Node.t()
  def build_set_locked_iq(group_jid, locked?, opts \\ []) when is_boolean(locked?) do
    {:ok, jid} = to_group_jid(group_jid)
    tag = if locked?, do: "locked", else: "unlocked"
    group_iq(opts, jid, "set", [Node.new(tag, %{}, nil)])
  end

  # group.go:1087 `SetGroupJoinApprovalMode`.
  @doc "Build the IQ turning admin approval of new members on or off."
  @spec build_set_join_approval_mode_iq(JID.t() | String.t(), boolean(), keyword()) :: Node.t()
  def build_set_join_approval_mode_iq(group_jid, on?, opts \\ []) when is_boolean(on?) do
    {:ok, jid} = to_group_jid(group_jid)
    state = if on?, do: "on", else: "off"

    group_iq(opts, jid, "set", [
      Node.new("membership_approval_mode", %{}, [Node.new("group_join", %{"state" => state}, nil)])
    ])
  end

  # group.go:1108 `SetGroupMemberAddMode`.
  @spec build_set_member_add_mode_iq(
          JID.t() | String.t(),
          :admin_add | :all_member_add,
          keyword()
        ) :: Node.t()
  @doc "Build the IQ choosing who may add members: `:admin_add` or `:all_member_add`."
  def build_set_member_add_mode_iq(group_jid, mode, opts \\ [])
      when mode in [:admin_add, :all_member_add] do
    {:ok, jid} = to_group_jid(group_jid)
    group_iq(opts, jid, "set", [Node.new("member_add_mode", %{}, Atom.to_string(mode))])
  end

  # send.go:679-692, the group branch of `SetDisappearingTimer`.
  @doc "Build the IQ setting a group's disappearing-messages timer in seconds (0 turns it off)."
  @spec build_set_disappearing_timer_iq(JID.t() | String.t(), non_neg_integer(), keyword()) ::
          Node.t()
  def build_set_disappearing_timer_iq(group_jid, seconds, opts \\ [])
      when is_integer(seconds) and seconds >= 0 do
    {:ok, jid} = to_group_jid(group_jid)

    child =
      if seconds == 0,
        do: Node.new("not_ephemeral", %{}, nil),
        else: Node.new("ephemeral", %{"expiration" => Integer.to_string(seconds)}, nil)

    group_iq(opts, jid, "set", [child])
  end

  # group.go:258 `GetGroupRequestParticipants`.
  @doc "Build the IQ listing pending requests to join a group."
  @spec build_get_request_participants_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_request_participants_iq(group_jid, opts \\ []) do
    {:ok, jid} = to_group_jid(group_jid)
    group_iq(opts, jid, "get", [Node.new("membership_approval_requests", %{}, nil)])
  end

  # group.go:288 `UpdateGroupRequestParticipants`; Go sends the JIDs as given.
  @spec build_update_request_participants_iq(
          JID.t() | String.t(),
          [JID.t() | String.t()],
          :approve | :reject,
          keyword()
        ) :: Node.t()
  @doc "Build the IQ approving or rejecting join requests from `participants`."
  def build_update_request_participants_iq(group_jid, participants, action, opts \\ [])
      when action in [:approve, :reject] do
    {:ok, jid} = to_group_jid(group_jid)

    children =
      Enum.map(participants, fn p ->
        {:ok, parsed} = to_jid(p)
        Node.new("participant", %{"jid" => parsed}, nil)
      end)

    group_iq(opts, jid, "set", [
      Node.new("membership_requests_action", %{}, [
        Node.new(Atom.to_string(action), %{}, children)
      ])
    ])
  end

  # group.go:490 `GetGroupInfoFromLink`; a full chat.whatsapp.com URL is accepted.
  @doc "Build the IQ previewing the group behind an invite link without joining it."
  @spec build_get_info_from_link_iq(String.t(), keyword()) :: Node.t()
  def build_get_info_from_link_iq(code, opts \\ []) when is_binary(code) do
    code = String.replace_prefix(code, @invite_link_prefix, "")

    group_iq(opts, @group_server_jid, "get", [
      Node.new("invite", %{"code" => code}, nil)
    ])
  end

  # group.go:451 `GetGroupInfoFromInvite` (invite *messages*, not links).
  @spec build_get_info_from_invite_iq(
          JID.t() | String.t(),
          JID.t() | String.t(),
          String.t(),
          integer(),
          keyword()
        ) :: Node.t()
  @doc "Build the IQ previewing a group from an invite message's code, expiry and inviter."
  def build_get_info_from_invite_iq(group_jid, inviter, code, expiration, opts \\ [])
      when is_binary(code) and is_integer(expiration) do
    {:ok, jid} = to_group_jid(group_jid)
    {:ok, admin} = to_jid(inviter)

    group_iq(opts, jid, "get", [
      Node.new("query", %{}, [
        Node.new(
          "add_request",
          %{"code" => code, "expiration" => Integer.to_string(expiration), "admin" => admin},
          nil
        )
      ])
    ])
  end

  @doc "List every group we are in, members included. Mirrors Go's `GetJoinedGroups`."
  @spec get_joined_groups(pid() | String.t(), keyword()) :: {:ok, [Info.t()]} | {:error, term()}
  def get_joined_groups(session, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, resp} <- Session.send_iq(session, build_get_joined_groups_iq(opts), timeout),
         %Node{} = groups <- Node.get_child(resp, "groups") do
      {:ok, groups |> Node.get_children("group") |> Enum.map(&parse_group_node/1)}
    else
      nil -> {:error, :missing_groups_node}
      err -> err
    end
  end

  # --- Live wrappers ---------------------------------------------------------

  @doc """
  Create a group via live IQ. Returns `{:ok, %Info{}}` on success.

  Mirrors Go's `CreateGroup`.
  """
  @spec create_group(pid() | String.t(), String.t(), [JID.t() | String.t()], keyword()) ::
          {:ok, Info.t()} | {:error, term()}
  def create_group(session, name, participants, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    iq = build_create_iq(name, participants, opts)

    with {:ok, resp} <- Session.send_iq(session, iq, timeout),
         %Node{} = group_node <- Node.get_child(resp, "group") do
      {:ok, parse_group_node(group_node)}
    else
      nil -> {:error, :missing_group_node}
      err -> err
    end
  end

  @doc "Leave a group. Mirrors Go's `LeaveGroup`."
  @spec leave_group(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          :ok | {:error, term()}
  def leave_group(session, group_jid, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    case Session.send_iq(session, build_leave_iq(group_jid, opts), timeout) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  @doc "Fetch info for a group. Mirrors Go's `GetGroupInfo`."
  @spec get_group_info(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, Info.t()} | {:error, term()}
  def get_group_info(session, group_jid, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, resp} <- Session.send_iq(session, build_get_info_iq(group_jid, opts), timeout),
         %Node{} = group <- Node.get_child(resp, "group") do
      {:ok, parse_group_node(group)}
    else
      nil -> {:error, :missing_group_node}
      err -> err
    end
  end

  @doc "Update participants. `action` is `:add`/`:remove`/`:promote`/`:demote`."
  @spec update_participants(
          pid() | String.t(),
          JID.t() | String.t(),
          [JID.t() | String.t()],
          :add | :remove | :promote | :demote,
          keyword()
        ) :: {:ok, [map()]} | {:error, term()}
  def update_participants(session, group_jid, participants, action, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    iq = build_update_participants_iq(group_jid, participants, action, opts)

    with {:ok, resp} <- Session.send_iq(session, iq, timeout),
         %Node{} = action_node <- Node.get_child(resp, Atom.to_string(action)) do
      participants_out =
        action_node
        |> Node.get_children("participant")
        |> Enum.map(&parse_participant/1)

      {:ok, participants_out}
    else
      nil -> {:error, :missing_action_response}
      err -> err
    end
  end

  @doc "Set group name. Mirrors Go's `SetGroupName`."
  @spec set_group_name(pid() | String.t(), JID.t() | String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def set_group_name(session, group_jid, name, opts \\ []) do
    one_shot(session, build_set_name_iq(group_jid, name, opts), opts)
  end

  @doc "Set group topic. Mirrors Go's `SetGroupTopic`."
  @spec set_group_topic(pid() | String.t(), JID.t() | String.t(), String.t(), keyword()) ::
          :ok | {:error, term()}
  def set_group_topic(session, group_jid, topic, opts \\ []) do
    one_shot(session, build_set_topic_iq(group_jid, topic, opts), opts)
  end

  @doc """
  Fetch (or regenerate) the invite link for a group. Returns the bare code
  (the path component of `https://chat.whatsapp.com/<code>`).
  """
  @spec get_invite_link(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def get_invite_link(session, group_jid, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, resp} <-
           Session.send_iq(session, build_get_invite_link_iq(group_jid, opts), timeout),
         %Node{} = invite <- Node.get_child(resp, "invite") do
      case Node.attr(invite, "code") do
        code when is_binary(code) -> {:ok, code}
        _ -> {:error, :missing_invite_code}
      end
    else
      nil -> {:error, :missing_invite_node}
      err -> err
    end
  end

  @doc """
  Join a group via an invite code. Returns `{:ok, group_jid}`.
  """
  @spec join_via_invite(pid() | String.t(), String.t(), keyword()) ::
          {:ok, JID.t()} | {:error, term()}
  def join_via_invite(session, code, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, resp} <- Session.send_iq(session, build_join_via_invite_iq(code, opts), timeout),
         %Node{} = group <- Node.get_child(resp, "group") do
      joined_group_jid(Node.attr(group, "jid"))
    else
      nil -> {:error, :missing_group_node}
      err -> err
    end
  end

  defp joined_group_jid(%JID{} = j), do: {:ok, j}

  defp joined_group_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, j} -> {:ok, j}
      _ -> {:error, :bad_group_jid}
    end
  end

  defp joined_group_jid(_), do: {:error, :missing_group_jid}

  @doc "Turn announce-only mode on or off. Mirrors Go's `SetGroupAnnounce`."
  @spec set_group_announce(pid() | String.t(), JID.t() | String.t(), boolean(), keyword()) ::
          :ok | {:error, term()}
  def set_group_announce(session, group_jid, announce?, opts \\ []) do
    one_shot(session, build_set_announce_iq(group_jid, announce?, opts), opts)
  end

  @doc "Lock or unlock group info editing. Mirrors Go's `SetGroupLocked`."
  @spec set_group_locked(pid() | String.t(), JID.t() | String.t(), boolean(), keyword()) ::
          :ok | {:error, term()}
  def set_group_locked(session, group_jid, locked?, opts \\ []) do
    one_shot(session, build_set_locked_iq(group_jid, locked?, opts), opts)
  end

  @spec set_group_join_approval_mode(
          pid() | String.t(),
          JID.t() | String.t(),
          boolean(),
          keyword()
        ) :: :ok | {:error, term()}
  @doc "Turn admin approval of join requests on or off. Mirrors Go's `SetGroupJoinApprovalMode`."
  def set_group_join_approval_mode(session, group_jid, on?, opts \\ []) do
    one_shot(session, build_set_join_approval_mode_iq(group_jid, on?, opts), opts)
  end

  @spec set_group_member_add_mode(
          pid() | String.t(),
          JID.t() | String.t(),
          :admin_add | :all_member_add,
          keyword()
        ) :: :ok | {:error, term()}
  @doc "Choose who may add members. Mirrors Go's `SetGroupMemberAddMode`."
  def set_group_member_add_mode(session, group_jid, mode, opts \\ []) do
    one_shot(session, build_set_member_add_mode_iq(group_jid, mode, opts), opts)
  end

  @spec set_disappearing_timer(
          pid() | String.t(),
          JID.t() | String.t(),
          non_neg_integer(),
          keyword()
        ) :: :ok | {:error, term()}
  @doc "Set a group's disappearing-messages timer in seconds. Mirrors Go's `SetDisappearingTimer` for groups."
  def set_disappearing_timer(session, group_jid, seconds, opts \\ []) do
    case one_shot(session, build_set_disappearing_timer_iq(group_jid, seconds, opts), opts) do
      {:error, {:iq_error, 400, _}} -> {:error, :invalid_disappearing_timer}
      other -> other
    end
  end

  @doc "Set a group's photo (a JPEG) or remove it with `nil`. Mirrors Go's `SetGroupPhoto`."
  @spec set_group_photo(pid() | String.t(), JID.t() | String.t(), binary() | nil, keyword()) ::
          {:ok, String.t() | :removed} | {:error, term()}
  def set_group_photo(session, group_jid, jpeg, opts \\ []) do
    with {:ok, jid} <- to_group_jid(group_jid) do
      Whatsmeow.Profile.set_profile_picture(session, jpeg, Keyword.put(opts, :target, jid))
    end
  end

  @doc "List pending join requests as `%{jid, requested_at}`. Mirrors Go's `GetGroupRequestParticipants`."
  @spec get_group_request_participants(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, [%{jid: JID.t() | nil, requested_at: integer() | nil}]} | {:error, term()}
  def get_group_request_participants(session, group_jid, opts \\ []) do
    iq = build_get_request_participants_iq(group_jid, opts)

    with {:ok, resp} <- request(session, iq, opts) do
      parse_request_participants(resp)
    end
  end

  @spec update_group_request_participants(
          pid() | String.t(),
          JID.t() | String.t(),
          [JID.t() | String.t()],
          :approve | :reject,
          keyword()
        ) :: {:ok, [map()]} | {:error, term()}
  @doc "Approve or reject join requests. Mirrors Go's `UpdateGroupRequestParticipants`."
  def update_group_request_participants(session, group_jid, participants, action, opts \\ []) do
    iq = build_update_request_participants_iq(group_jid, participants, action, opts)

    with {:ok, resp} <- request(session, iq, opts) do
      parse_request_action(resp, action)
    end
  end

  @doc "Preview the group behind an invite link without joining. Mirrors Go's `GetGroupInfoFromLink`."
  @spec get_group_info_from_link(pid() | String.t(), String.t(), keyword()) ::
          {:ok, Info.t()} | {:error, term()}
  def get_group_info_from_link(session, code, opts \\ []) do
    case request(session, build_get_info_from_link_iq(code, opts), opts) do
      {:ok, resp} -> group_child(resp)
      {:error, {:iq_error, 410, _}} -> {:error, :invite_link_revoked}
      {:error, {:iq_error, 406, _}} -> {:error, :invite_link_invalid}
      err -> err
    end
  end

  @spec get_group_info_from_invite(
          pid() | String.t(),
          JID.t() | String.t(),
          JID.t() | String.t(),
          String.t(),
          integer(),
          keyword()
        ) :: {:ok, Info.t()} | {:error, term()}
  @doc "Preview a group from an invite message. Mirrors Go's `GetGroupInfoFromInvite`."
  def get_group_info_from_invite(session, group_jid, inviter, code, expiration, opts \\ []) do
    iq = build_get_info_from_invite_iq(group_jid, inviter, code, expiration, opts)

    with {:ok, resp} <- request(session, iq, opts) do
      group_child(resp)
    end
  end

  defp group_child(resp) do
    case Node.get_child(resp, "group") do
      %Node{} = group -> {:ok, parse_group_node(group)}
      nil -> {:error, :missing_group_node}
    end
  end

  # --- Parsers ---------------------------------------------------------------

  # group.go:265-278.
  @doc "Parse a join-request list reply into `[%{jid, requested_at}]`."
  @spec parse_request_participants(Node.t()) ::
          {:ok, [%{jid: JID.t() | nil, requested_at: integer() | nil}]} | {:error, term()}
  def parse_request_participants(%Node{} = resp) do
    case Node.get_child(resp, "membership_approval_requests") do
      %Node{} = requests ->
        {:ok,
         requests
         |> Node.get_children("membership_approval_request")
         |> Enum.map(fn req ->
           %{
             jid: parse_jid_attr(Node.attr(req, "jid")),
             requested_at: coerce_int(Node.attr(req, "request_time"))
           }
         end)}

      nil ->
        {:error, :missing_membership_approval_requests}
    end
  end

  # group.go:305-321.
  @doc "Parse an approve / reject reply into the participants it touched (`:error` set per failure)."
  @spec parse_request_action(Node.t(), :approve | :reject) :: {:ok, [map()]} | {:error, term()}
  def parse_request_action(%Node{} = resp, action) when action in [:approve, :reject] do
    with %Node{} = req <- Node.get_child(resp, "membership_requests_action"),
         %Node{} = done <- Node.get_child(req, Atom.to_string(action)) do
      {:ok, done |> Node.get_children("participant") |> Enum.map(&parse_participant/1)}
    else
      nil -> {:error, :missing_membership_requests_action}
    end
  end

  @doc "Parse a `<group>` node into a `%Info{}`."
  @spec parse_group_node(Node.t()) :: Info.t()
  def parse_group_node(%Node{} = node) do
    %Info{
      jid: group_jid_attr(Node.attr(node, "id") || Node.attr(node, "jid")),
      owner: parse_jid_attr(Node.attr(node, "creator")),
      name: maybe_text(Node.get_child(node, "subject")) || Node.attr(node, "subject"),
      name_set_at: coerce_int(Node.attr(node, "s_t")),
      name_set_by: parse_jid_attr(Node.attr(node, "s_o")),
      topic: maybe_text(Node.get_child(node, "description") |> body_of()),
      topic_id:
        case Node.get_child(node, "description") do
          %Node{} = d -> Node.attr(d, "id")
          _ -> nil
        end,
      topic_set_at: coerce_int(Node.attr(node, "d_t")),
      topic_set_by: parse_jid_attr(Node.attr(node, "d_o")),
      creation: coerce_int(Node.attr(node, "creation")),
      participants:
        node
        |> Node.get_children("participant")
        |> Enum.map(&parse_participant/1),
      is_announce?: Node.get_child(node, "announcement") != nil,
      is_locked?: Node.get_child(node, "locked") != nil,
      is_ephemeral?: Node.get_child(node, "ephemeral") != nil,
      addressing_mode: Node.attr(node, "addressing_mode"),
      disappearing_timer:
        case Node.get_child(node, "ephemeral") do
          %Node{} = e -> coerce_int(Node.attr(e, "expiration"))
          _ -> nil
        end
    }
  end

  defp body_of(nil), do: nil
  defp body_of(%Node{} = desc), do: Node.get_child(desc, "body")

  defp parse_participant(%Node{} = node) do
    %{
      jid: parse_jid_attr(Node.attr(node, "jid")),
      role:
        case Node.attr(node, "type") do
          "admin" -> :admin
          "superadmin" -> :super_admin
          _ -> :member
        end,
      # group.go:728: non-zero `error` marks a participant the change failed for.
      error: coerce_int(Node.attr(node, "error"))
    }
  end

  # --- Helpers ---------------------------------------------------------------

  defp group_iq(opts, to, type, children) do
    id = Keyword.get(opts, :id) || IQ.generate_id()

    Node.new(
      "iq",
      %{"id" => id, "to" => to, "type" => type, "xmlns" => @namespace},
      children
    )
  end

  defp one_shot(session, iq, opts) do
    case request(session, iq, opts) do
      {:ok, _} -> :ok
      err -> err
    end
  end

  defp request(session, iq, opts) do
    session
    |> Session.send_iq(iq, Keyword.get(opts, :timeout, @default_timeout))
    |> IQ.check()
  end

  defp to_jid(%JID{} = j), do: {:ok, j}

  defp to_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, j} -> {:ok, j}
      err -> err
    end
  end

  defp to_group_jid(%JID{server: "g.us"} = j), do: {:ok, j}

  defp to_group_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, %JID{server: "g.us"} = j} -> {:ok, j}
      {:ok, _} -> {:error, :not_a_group_jid}
      err -> err
    end
  end

  defp to_group_jid(_), do: {:error, :not_a_group_jid}

  # The server sends a group's `id` bare ("120363…"); Go builds it as `NewJID(id, GroupServer)`.
  # Parsed as it came, every Info.jid had no server: a send to it took the 1:1 path and failed.
  defp group_jid_attr(id) when is_binary(id) and id != "" do
    if String.contains?(id, "@"), do: parse_jid_attr(id), else: %JID{user: id, server: "g.us"}
  end

  defp group_jid_attr(other), do: parse_jid_attr(other)

  defp parse_jid_attr(nil), do: nil
  defp parse_jid_attr(%JID{} = j), do: j

  defp parse_jid_attr(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, j} -> j
      _ -> nil
    end
  end

  defp parse_jid_attr(_), do: nil

  defp maybe_text(nil), do: nil
  defp maybe_text(%Node{content: c}) when is_binary(c), do: c
  defp maybe_text(%Node{}), do: nil

  defp coerce_int(nil), do: nil
  defp coerce_int(n) when is_integer(n), do: n

  defp coerce_int(bin) when is_binary(bin) do
    case Integer.parse(bin) do
      {n, ""} -> n
      _ -> nil
    end
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
end
