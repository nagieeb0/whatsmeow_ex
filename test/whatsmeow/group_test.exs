defmodule Whatsmeow.GroupTest do
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Group
  alias Whatsmeow.Group.Info
  alias Whatsmeow.Types.JID

  defp group_jid, do: "1234567890-9876543210@g.us"

  describe "build_create_iq/3" do
    test "basic create" do
      iq = Group.build_create_iq("test group", ["1@s.whatsapp.net", "2@s.whatsapp.net"], id: "FX")

      assert iq.tag == "iq"
      assert iq.attrs["xmlns"] == "w:g2"
      assert iq.attrs["type"] == "set"
      assert iq.attrs["to"] == %Whatsmeow.Types.JID{user: "", server: "g.us"}
      assert iq.attrs["id"] == "FX"

      [create] = iq.content
      assert create.tag == "create"
      assert create.attrs == %{"subject" => "test group"}

      # Go's CreateGroup order, with the three children it always sends.
      assert Enum.map(create.content, & &1.tag) ==
               ~w(participant participant member_add_mode ephemeral membership_approval_mode)

      [_, _, add_mode, eph, approval] = create.content
      assert add_mode.content == "all_member_add"
      assert eph.attrs == %{"expiration" => "0"}
      assert [%{tag: "group_join", attrs: %{"state" => "off"}}] = approval.content
    end

    test "announce + locked + ephemeral_seconds" do
      iq =
        Group.build_create_iq("g", ["1@s.whatsapp.net"],
          announce?: true,
          locked?: true,
          ephemeral_seconds: 86_400
        )

      [create] = iq.content
      tags = Enum.map(create.content, & &1.tag)
      assert "announcement" in tags
      assert "locked" in tags
      assert "ephemeral" in tags

      eph = Enum.find(create.content, &(&1.tag == "ephemeral"))
      assert eph.attrs["expiration"] == "86400"
    end

    test "participants are downgraded to non-AD JIDs" do
      {:ok, ad} = JID.parse("99999.0:5@s.whatsapp.net")
      iq = Group.build_create_iq("g", [ad])

      [create] = iq.content
      [participant | _] = create.content
      assert participant.attrs["jid"].user == "99999"
      assert participant.attrs["jid"].device == 0
      assert participant.attrs["jid"].agent == 0
    end
  end

  # Go's `GetJoinedGroups` (group.go:538): participating > participants + description.
  describe "build_get_joined_groups_iq/1" do
    test "asks for members and descriptions of every group we are in" do
      iq = Group.build_get_joined_groups_iq(id: "q1")
      assert %{"xmlns" => "w:g2", "type" => "get"} = iq.attrs
      assert [%Node{tag: "participating", content: kids}] = iq.content
      assert Enum.map(kids, & &1.tag) == ["participants", "description"]
    end
  end

  describe "parse_group_node/1 jid" do
    test "a bare id becomes a g.us JID, as Go's NewJID(id, GroupServer)" do
      node = Node.new("group", %{"id" => "120363432711947716"}, [])

      assert %Info{jid: %JID{user: "120363432711947716", server: "g.us"}} =
               Group.parse_group_node(node)
    end

    test "a full JID is kept" do
      node = Node.new("group", %{"jid" => "120363432711947716@g.us"}, [])
      assert %Info{jid: %JID{server: "g.us"}} = Group.parse_group_node(node)
    end
  end

  describe "parse_group_node/1 addressing_mode" do
    test "reads the LID addressing mode off the <group>" do
      node = Node.new("group", %{"id" => "120363000000000001", "addressing_mode" => "lid"}, [])
      assert %Info{addressing_mode: "lid"} = Group.parse_group_node(node)

      assert %Info{addressing_mode: nil} =
               Group.parse_group_node(Node.new("group", %{"id" => "1"}, []))
    end
  end

  describe "build_leave_iq/2" do
    test "<iq><leave><group id=…/></leave></iq>" do
      iq = Group.build_leave_iq(group_jid(), id: "X")
      assert iq.attrs["type"] == "set"
      [leave] = iq.content
      [group] = leave.content
      assert group.tag == "group"
      assert %JID{server: "g.us"} = group.attrs["id"]
    end

    test "rejects non-group JIDs" do
      assert_raise MatchError, fn ->
        Group.build_leave_iq("12345@s.whatsapp.net")
      end
    end
  end

  describe "build_get_info_iq/2" do
    test "type=get + xmlns=w:g2 + <query>" do
      iq = Group.build_get_info_iq(group_jid())
      assert iq.attrs["type"] == "get"
      [query] = iq.content
      assert query.tag == "query"
      assert query.attrs["request"] == "interactive"
    end
  end

  describe "build_set_name_iq/3" do
    test "<subject>name</subject>" do
      iq = Group.build_set_name_iq(group_jid(), "New Name")
      [subject] = iq.content
      assert subject.tag == "subject"
      assert subject.content == "New Name"
    end
  end

  describe "build_set_topic_iq/3" do
    test "topic body + auto-generated description id" do
      iq = Group.build_set_topic_iq(group_jid(), "the topic")
      [desc] = iq.content
      assert desc.tag == "description"
      assert is_binary(desc.attrs["id"])
      refute Map.has_key?(desc.attrs, "prev")

      [body] = desc.content
      assert body.tag == "body"
      assert body.content == "the topic"
    end

    test "previous_id sets the prev attr" do
      iq =
        Group.build_set_topic_iq(group_jid(), "new",
          description_id: "DESC-NEW",
          previous_id: "DESC-OLD"
        )

      [desc] = iq.content
      assert desc.attrs["id"] == "DESC-NEW"
      assert desc.attrs["prev"] == "DESC-OLD"
    end
  end

  describe "build_update_participants_iq/4" do
    for action <- [:add, :remove, :promote, :demote] do
      test "action #{inspect(action)} produces <#{action}><participant/></#{action}>" do
        iq =
          Group.build_update_participants_iq(group_jid(), ["1@s.whatsapp.net"], unquote(action))

        [action_node] = iq.content
        assert action_node.tag == Atom.to_string(unquote(action))
        [p] = action_node.content
        assert p.tag == "participant"
        assert p.attrs["jid"].user == "1"
      end
    end
  end

  describe "build_get_invite_link_iq/2" do
    test "default get" do
      iq = Group.build_get_invite_link_iq(group_jid())
      assert iq.attrs["type"] == "get"
      [invite] = iq.content
      assert invite.tag == "invite"
      refute Map.has_key?(invite.attrs, "reset")
    end

    test "reset?: true is a set of the bare <invite/> (Go GetGroupInviteLink)" do
      iq = Group.build_get_invite_link_iq(group_jid(), reset?: true)
      assert iq.attrs["type"] == "set"
      [invite] = iq.content
      assert invite.attrs == %{}
    end

    test "join accepts a pasted link: prefix and query stripped (Go stripURLPrefix)" do
      iq = Group.build_join_via_invite_iq("https://chat.whatsapp.com/AbC123?mode=ac_t")
      assert [%{tag: "invite", attrs: %{"code" => "AbC123"}}] = iq.content
    end
  end

  describe "build_join_via_invite_iq/2" do
    test "embeds the code attr" do
      iq = Group.build_join_via_invite_iq("ABC123")
      [invite] = iq.content
      assert invite.tag == "invite"
      assert invite.attrs["code"] == "ABC123"
    end
  end

  describe "parse_group_node/1" do
    test "decodes core attrs + participants" do
      node =
        Node.new(
          "group",
          %{
            "id" => "1234567890-9876543210@g.us",
            "creator" => "111@s.whatsapp.net",
            "subject" => "my group",
            "creation" => "1715000000"
          },
          [
            Node.new("participant", %{"jid" => "111@s.whatsapp.net", "type" => "superadmin"}, nil),
            Node.new("participant", %{"jid" => "222@s.whatsapp.net"}, nil)
          ]
        )

      info = Group.parse_group_node(node)
      assert %Info{} = info
      assert info.jid.server == "g.us"
      assert info.owner.user == "111"
      assert info.name == "my group"
      assert info.creation == 1_715_000_000
      assert [p1, p2] = info.participants
      assert p1.role == :super_admin
      assert p2.role == :member
    end

    test "ephemeral expiration carried through" do
      node =
        Node.new(
          "group",
          %{"id" => "1@g.us"},
          [Node.new("ephemeral", %{"expiration" => "604800"}, nil)]
        )

      info = Group.parse_group_node(node)
      assert info.is_ephemeral?
      assert info.disappearing_timer == 604_800
    end

    test "announcement + locked flags" do
      node =
        Node.new(
          "group",
          %{"id" => "1@g.us"},
          [
            Node.new("announcement", %{}, nil),
            Node.new("locked", %{}, nil)
          ]
        )

      info = Group.parse_group_node(node)
      assert info.is_announce?
      assert info.is_locked?
    end
  end

  # --- admin settings (group.go / send.go) ------------------------------------

  defp parsed_group, do: JID.parse!(group_jid())

  defp w_g2_set(iq) do
    assert %Node{tag: "iq", attrs: %{"id" => "X", "type" => "set", "xmlns" => "w:g2"}} = iq
    assert iq.attrs["to"] == parsed_group()
    iq.content
  end

  # group.go:414 SetGroupAnnounce
  describe "build_set_announce_iq/3" do
    test "announcement / not_announcement" do
      assert [%Node{tag: "announcement", attrs: %{}, content: nil}] =
               w_g2_set(Group.build_set_announce_iq(group_jid(), true, id: "X"))

      assert [%Node{tag: "not_announcement", attrs: %{}, content: nil}] =
               w_g2_set(Group.build_set_announce_iq(group_jid(), false, id: "X"))
    end
  end

  # group.go:404 SetGroupLocked
  describe "build_set_locked_iq/3" do
    test "locked / unlocked" do
      assert [%Node{tag: "locked", attrs: %{}, content: nil}] =
               w_g2_set(Group.build_set_locked_iq(group_jid(), true, id: "X"))

      assert [%Node{tag: "unlocked", attrs: %{}, content: nil}] =
               w_g2_set(Group.build_set_locked_iq(group_jid(), false, id: "X"))
    end
  end

  # group.go:1087 SetGroupJoinApprovalMode
  describe "build_set_join_approval_mode_iq/3" do
    test "membership_approval_mode > group_join state" do
      for {on?, state} <- [{true, "on"}, {false, "off"}] do
        assert [
                 %Node{
                   tag: "membership_approval_mode",
                   attrs: %{},
                   content: [%Node{tag: "group_join", attrs: %{"state" => ^state}, content: nil}]
                 }
               ] = w_g2_set(Group.build_set_join_approval_mode_iq(group_jid(), on?, id: "X"))
      end
    end
  end

  # group.go:1108 SetGroupMemberAddMode
  describe "build_set_member_add_mode_iq/3" do
    test "member_add_mode carries the mode as its content" do
      assert [%Node{tag: "member_add_mode", attrs: %{}, content: "admin_add"}] =
               w_g2_set(Group.build_set_member_add_mode_iq(group_jid(), :admin_add, id: "X"))

      assert [%Node{tag: "member_add_mode", content: "all_member_add"}] =
               w_g2_set(Group.build_set_member_add_mode_iq(group_jid(), :all_member_add, id: "X"))
    end
  end

  # send.go:679-692 SetDisappearingTimer, group branch
  describe "build_set_disappearing_timer_iq/3" do
    test "a timer is <ephemeral expiration=seconds/>" do
      assert [%Node{tag: "ephemeral", attrs: %{"expiration" => "604800"}, content: nil}] =
               w_g2_set(Group.build_set_disappearing_timer_iq(group_jid(), 604_800, id: "X"))
    end

    test "zero is <not_ephemeral/>" do
      assert [%Node{tag: "not_ephemeral", attrs: %{}, content: nil}] =
               w_g2_set(Group.build_set_disappearing_timer_iq(group_jid(), 0, id: "X"))
    end
  end

  # group.go:258 GetGroupRequestParticipants
  describe "join requests" do
    test "build_get_request_participants_iq/2" do
      iq = Group.build_get_request_participants_iq(group_jid(), id: "X")
      assert %{"type" => "get", "xmlns" => "w:g2", "id" => "X"} = iq.attrs
      assert iq.attrs["to"] == parsed_group()
      assert [%Node{tag: "membership_approval_requests", attrs: %{}, content: nil}] = iq.content
    end

    test "parse_request_participants/1 reads jid + request_time" do
      resp =
        Node.new("iq", %{"type" => "result"}, [
          Node.new("membership_approval_requests", %{}, [
            Node.new("membership_approval_request", %{
              "jid" => JID.parse!("111@s.whatsapp.net"),
              "request_time" => "1700000000"
            })
          ])
        ])

      assert {:ok, [%{jid: %JID{user: "111"}, requested_at: 1_700_000_000}]} =
               Group.parse_request_participants(resp)

      assert {:error, :missing_membership_approval_requests} =
               Group.parse_request_participants(Node.new("iq", %{}, []))
    end

    # group.go:288 UpdateGroupRequestParticipants
    test "build_update_request_participants_iq/4" do
      iq =
        Group.build_update_request_participants_iq(
          group_jid(),
          ["111@s.whatsapp.net", "222@lid"],
          :approve,
          id: "X"
        )

      assert [
               %Node{
                 tag: "membership_requests_action",
                 attrs: %{},
                 content: [%Node{tag: "approve", attrs: %{}, content: [p1, p2]}]
               }
             ] = w_g2_set(iq)

      assert %Node{tag: "participant", attrs: %{"jid" => %JID{user: "111"}}, content: nil} = p1
      assert %Node{tag: "participant", attrs: %{"jid" => %JID{user: "222", server: "lid"}}} = p2

      assert [%Node{content: [%Node{tag: "reject"}]}] =
               w_g2_set(
                 Group.build_update_request_participants_iq(group_jid(), [], :reject, id: "X")
               )
    end

    test "parse_request_action/2 keeps the per-participant error code" do
      resp =
        Node.new("iq", %{"type" => "result"}, [
          Node.new("membership_requests_action", %{}, [
            Node.new("reject", %{}, [
              Node.new("participant", %{"jid" => JID.parse!("111@s.whatsapp.net")}),
              Node.new("participant", %{"jid" => JID.parse!("222@s.whatsapp.net"), "error" => "404"})
            ])
          ])
        ])

      assert {:ok, [%{jid: %JID{user: "111"}, error: nil}, %{jid: %JID{user: "222"}, error: 404}]} =
               Group.parse_request_action(resp, :reject)

      assert {:error, :missing_membership_requests_action} =
               Group.parse_request_action(resp, :approve)
    end
  end

  # group.go:490 GetGroupInfoFromLink
  describe "build_get_info_from_link_iq/2" do
    test "asks g.us for the invite code, URL prefix stripped" do
      iq = Group.build_get_info_from_link_iq("https://chat.whatsapp.com/AbC123", id: "X")
      assert %{"type" => "get", "xmlns" => "w:g2", "id" => "X"} = iq.attrs
      assert iq.attrs["to"] == %JID{user: "", server: "g.us"}
      assert [%Node{tag: "invite", attrs: %{"code" => "AbC123"}, content: nil}] = iq.content

      assert [%Node{attrs: %{"code" => "AbC123"}}] =
               Group.build_get_info_from_link_iq("AbC123").content
    end
  end

  # group.go:451 GetGroupInfoFromInvite
  describe "build_get_info_from_invite_iq/5" do
    test "query > add_request code expiration admin" do
      iq =
        Group.build_get_info_from_invite_iq(
          group_jid(),
          "111@s.whatsapp.net",
          "CODE",
          1_700_000_000,
          id: "X"
        )

      assert %{"type" => "get", "xmlns" => "w:g2"} = iq.attrs
      assert iq.attrs["to"] == parsed_group()

      assert [
               %Node{
                 tag: "query",
                 content: [
                   %Node{
                     tag: "add_request",
                     attrs: %{
                       "code" => "CODE",
                       "expiration" => "1700000000",
                       "admin" => %JID{user: "111", server: "s.whatsapp.net"}
                     },
                     content: nil
                   }
                 ]
               }
             ] = iq.content
    end
  end
end
