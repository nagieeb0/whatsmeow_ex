defmodule Whatsmeow.NewsletterTest do
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Mex
  alias Whatsmeow.Newsletter
  alias Whatsmeow.Profile.PictureInfo
  alias Whatsmeow.Types.JID
  alias Whatsmeow.Types.Newsletter, as: Metadata
  alias Whatsmeow.Types.Newsletter.Message
  alias Whatsmeow.Types.Newsletter.Text
  alias Whatsmeow.Types.Newsletter.ThreadMeta
  alias Whatsmeow.Types.Newsletter.ViewerMeta

  @channel "120363026XXXXXXXXX@newsletter"

  describe "build_subscribe_live_updates_iq/2" do
    test "canonical shape" do
      iq = Newsletter.build_subscribe_live_updates_iq(@channel, id: "FX")

      assert iq.tag == "iq"
      assert iq.attrs["xmlns"] == "newsletter"
      assert iq.attrs["type"] == "set"
      assert iq.attrs["id"] == "FX"
      assert iq.attrs["to"].server == "newsletter"
      [lu] = iq.content
      assert lu.tag == "live_updates"
    end

    test "rejects non-newsletter JIDs" do
      assert_raise MatchError, fn ->
        Newsletter.build_subscribe_live_updates_iq("12345@s.whatsapp.net")
      end
    end
  end

  describe "build_mark_viewed_node/3" do
    test "produces <receipt type=view><list><item server_id=N>...>" do
      node = Newsletter.build_mark_viewed_node(@channel, [100, 101, 102], id: "RX")

      assert node.tag == "receipt"
      assert node.attrs["type"] == "view"
      assert node.attrs["id"] == "RX"

      [list] = node.content
      assert list.tag == "list"
      items = list.content
      assert length(items) == 3
      assert Enum.map(items, & &1.attrs["server_id"]) == ["100", "101", "102"]
    end

    test "string server_ids pass through as-is" do
      node = Newsletter.build_mark_viewed_node(@channel, ["abc"])
      [list] = node.content
      [item] = list.content
      assert item.attrs["server_id"] == "abc"
    end
  end

  describe "build_send_reaction_node/4" do
    test "adding a reaction (code attr present, no edit)" do
      node = Newsletter.build_send_reaction_node(@channel, 42, "🐈️", message_id: "MID-1")

      assert node.tag == "message"
      assert node.attrs["type"] == "reaction"
      assert node.attrs["server_id"] == "42"
      assert node.attrs["id"] == "MID-1"
      refute Map.has_key?(node.attrs, "edit")

      [reaction] = node.content
      assert reaction.tag == "reaction"
      assert reaction.attrs["code"] == "🐈️"
    end

    test "removing a reaction: empty string → edit=7, no code attr" do
      node = Newsletter.build_send_reaction_node(@channel, 42, "")
      assert node.attrs["edit"] == "7"

      [reaction] = node.content
      refute Map.has_key?(reaction.attrs, "code")
    end

    test "auto-generates a message_id when not provided" do
      node = Newsletter.build_send_reaction_node(@channel, 42, "👍")
      assert is_binary(node.attrs["id"])
      assert String.starts_with?(node.attrs["id"], "3EB0")
    end
  end

  @server %JID{user: "", server: "s.whatsapp.net"}

  defp mex_query(%Node{tag: "iq", attrs: attrs, content: [query]}) do
    assert attrs["xmlns"] == "w:mex"
    assert attrs["type"] == "get"
    assert attrs["to"] == @server
    assert %Node{tag: "query", attrs: %{"query_id" => query_id}, content: json} = query
    {query_id, json}
  end

  # newsletter.go:249-273 getNewsletterInfo / GetNewsletterInfo
  describe "build_get_info_iq/2" do
    test "fetch query with the JID key and viewer metadata" do
      {query_id, json} = mex_query(Newsletter.build_get_info_iq(@channel, id: "I"))
      assert query_id == "6563316087068696"

      assert json ==
               ~s({"variables":{"fetch_creation_time":true,"fetch_full_image":true,"fetch_viewer_metadata":true,"input":{"key":"#{@channel}","type":"JID"}}})
    end
  end

  # newsletter.go:279 GetNewsletterInfoWithInvite + user.go:42 stripURLPrefix
  describe "build_get_info_with_invite_iq/2" do
    test "full link stripped of prefix and query, no viewer metadata" do
      {query_id, json} =
        mex_query(
          Newsletter.build_get_info_with_invite_iq("https://whatsapp.com/channel/0029Va?x=1")
        )

      assert query_id == "6563316087068696"

      assert json ==
               ~s({"variables":{"fetch_creation_time":true,"fetch_full_image":true,"fetch_viewer_metadata":false,"input":{"key":"0029Va","type":"INVITE"}}})
    end

    test "a bare code passes through untouched" do
      {_, json} = mex_query(Newsletter.build_get_info_with_invite_iq("0029Va?x=1"))
      assert json =~ ~s("key":"0029Va?x=1")
    end
  end

  # newsletter.go:291 GetSubscribedNewsletters
  test "build_get_subscribed_iq/1: empty variables" do
    assert {"6388546374527196", ~s({"variables":{}})} =
             mex_query(Newsletter.build_get_subscribed_iq(id: "S"))
  end

  # newsletter.go:303-327 CreateNewsletter
  describe "build_create_iq/2" do
    test "name only: description and picture omitted" do
      assert {"6234210096708695", ~s({"variables":{"newsletter_input":{"name":"News"}}})} =
               mex_query(Newsletter.build_create_iq("News"))
    end

    test "struct field order, picture base64" do
      {_, json} =
        mex_query(Newsletter.build_create_iq("News", description: "d", picture: <<1, 2, 3>>))

      assert json ==
               ~s({"variables":{"newsletter_input":{"name":"News","description":"d","picture":"AQID"}}})
    end
  end

  # newsletter.go:351-376 NewsletterToggleMute / FollowNewsletter / UnfollowNewsletter
  test "toggle mute, follow, unfollow: {newsletter_id} with Go's query ids" do
    vars = ~s({"variables":{"newsletter_id":"#{@channel}"}})
    assert {"6274038279359549", ^vars} = mex_query(Newsletter.build_toggle_mute_iq(@channel, true))
    assert {"6068417879924485", ^vars} = mex_query(Newsletter.build_toggle_mute_iq(@channel, false))
    assert {"9926858900719341", ^vars} = mex_query(Newsletter.build_follow_iq(@channel))
    assert {"6392786840836363", ^vars} = mex_query(Newsletter.build_unfollow_iq(@channel))
  end

  # newsletter.go:334 AcceptTOSNotice
  test "build_accept_tos_notice_iq/3" do
    assert %Node{
             tag: "iq",
             attrs: %{"id" => "T", "xmlns" => "tos", "type" => "set", "to" => @server},
             content: [%Node{tag: "notice", attrs: %{"id" => "20601218", "stage" => "5"}}]
           } = Newsletter.build_accept_tos_notice_iq("20601218", "5", id: "T")
  end

  # newsletter.go:384 GetNewsletterMessages
  describe "build_get_messages_iq/2" do
    test "to the server, <messages type=jid jid=…> with count/before" do
      iq = Newsletter.build_get_messages_iq(@channel, id: "M", count: 50, before: 1234)

      assert %Node{attrs: %{"id" => "M", "xmlns" => "newsletter", "type" => "get", "to" => @server}} =
               iq

      assert [%Node{tag: "messages", attrs: attrs, content: nil}] = iq.content

      assert attrs == %{
               "type" => "jid",
               "jid" => JID.parse!(@channel),
               "count" => "50",
               "before" => "1234"
             }
    end

    test "zero / absent count and before are left out" do
      [%Node{attrs: attrs}] = Newsletter.build_get_messages_iq(@channel, count: 0).content
      assert attrs == %{"type" => "jid", "jid" => JID.parse!(@channel)}
    end
  end

  # newsletter.go:425 GetNewsletterMessageUpdates
  describe "build_get_message_updates_iq/2" do
    test "to the channel, since as unix seconds" do
      iq =
        Newsletter.build_get_message_updates_iq(@channel,
          count: 10,
          since: ~U[2024-01-01 00:00:00Z],
          after: 7
        )

      assert iq.attrs["to"] == JID.parse!(@channel)
      assert iq.attrs["xmlns"] == "newsletter"
      assert iq.attrs["type"] == "get"

      assert [
               %Node{
                 tag: "message_updates",
                 attrs: %{"count" => "10", "since" => "1704067200", "after" => "7"}
               }
             ] =
               iq.content
    end

    test "no params, no attrs" do
      assert [%Node{tag: "message_updates", attrs: attrs}] =
               Newsletter.build_get_message_updates_iq(@channel).content

      assert attrs == %{}
    end
  end

  # types/newsletter.go:100-148 NewsletterMetadata json tags
  @metadata %{
    "id" => @channel,
    "state" => %{"type" => "ACTIVE"},
    "thread_metadata" => %{
      "creation_time" => "1690000000",
      "invite" => "0029Va",
      "name" => %{"text" => "News", "id" => "n1", "update_time" => "1690000000123456"},
      "description" => %{"text" => "About", "id" => "d1", "update_time" => "0"},
      "subscribers_count" => "1234",
      "verification" => "VERIFIED",
      "picture" => %{
        "url" => "https://x/p",
        "id" => "p1",
        "type" => "IMAGE",
        "direct_path" => "/v/p",
        "hash" => "AQID"
      },
      "preview" => %{
        "url" => "https://x/q",
        "id" => "p1",
        "type" => "PREVIEW",
        "direct_path" => "/v/q"
      },
      "settings" => %{"reaction_codes" => %{"value" => "ALL"}}
    },
    "viewer_metadata" => %{"mute" => "OFF", "role" => "SUBSCRIBER"}
  }

  describe "parse_metadata/1" do
    test "every Go field, enums lowercased into known atoms" do
      assert {:ok,
              %Metadata{
                jid: %JID{server: "newsletter"} = jid,
                state: :active,
                thread_meta: %ThreadMeta{
                  creation_time: ~U[2023-07-22 04:26:40Z],
                  invite_code: "0029Va",
                  name: %Text{text: "News", id: "n1", update_time: name_time},
                  description: %Text{text: "About", id: "d1", update_time: nil},
                  subscriber_count: 1234,
                  verification: :verified,
                  picture: %PictureInfo{
                    url: "https://x/p",
                    id: "p1",
                    type: "IMAGE",
                    direct_path: "/v/p",
                    hash: <<1, 2, 3>>
                  },
                  preview: %PictureInfo{url: "https://x/q", hash: nil},
                  reaction_codes: :all
                },
                viewer_meta: %ViewerMeta{mute: :off, role: :subscriber}
              }} = Newsletter.parse_metadata(@metadata)

      assert JID.to_string(jid) == @channel
      assert name_time == DateTime.from_unix!(1_690_000_000_123_456, :microsecond)
    end

    test "invite fetch: no viewer metadata, unknown enum kept as a string" do
      json =
        @metadata
        |> Map.delete("viewer_metadata")
        |> put_in(["state", "type"], "NEW_STATE")

      assert {:ok, %Metadata{viewer_meta: nil, state: "new_state"}} =
               Newsletter.parse_metadata(json)
    end

    test "nil stays nil; bad subscriber count or id is an error" do
      assert {:ok, nil} = Newsletter.parse_metadata(nil)

      bad = put_in(@metadata, ["thread_metadata", "subscribers_count"], "many")
      assert {:error, {:bad_subscribers_count, "many"}} = Newsletter.parse_metadata(bad)

      assert {:error, {:bad_newsletter_id, nil}} =
               Newsletter.parse_metadata(Map.delete(@metadata, "id"))
    end

    test "end to end from a w:mex reply's xwa2_newsletter_subscribed" do
      body = Jason.encode!(%{"data" => %{"xwa2_newsletter_subscribed" => [@metadata]}})
      reply = Node.new("iq", %{"type" => "result"}, [Node.new("result", %{}, body)])

      assert {:ok, %{"xwa2_newsletter_subscribed" => [item]}} = Mex.parse_result(reply)
      assert {:ok, %Metadata{state: :active}} = Newsletter.parse_metadata(item)
    end
  end

  # notification.go:369 parseNewsletterMessages
  describe "parse_messages_reply/1 and parse_message_updates_reply/1" do
    setup do
      plaintext = WAWebProtobufsE2E.Message.encode(%WAWebProtobufsE2E.Message{conversation: "hi"})

      message =
        Node.new(
          "message",
          %{"server_id" => "101", "id" => "MID", "type" => "text", "t" => "1700000000"},
          [
            Node.new("plaintext", %{}, plaintext),
            Node.new("views_count", %{"count" => "42"}, nil),
            Node.new("forwards_count", %{"count" => "3"}, nil),
            Node.new("reactions", %{}, [
              Node.new("reaction", %{"code" => "👍", "count" => "5"}, nil),
              Node.new("reaction", %{"code" => "❤️", "count" => "2"}, nil)
            ])
          ]
        )

      %{messages: Node.new("messages", %{}, [message, Node.new("other", %{}, nil)])}
    end

    test "history reply: every field, non-message children skipped", %{messages: messages} do
      reply = Node.new("iq", %{"type" => "result"}, [messages])

      assert {:ok,
              [
                %Message{
                  server_id: 101,
                  id: "MID",
                  type: "text",
                  timestamp: ~U[2023-11-14 22:13:20Z],
                  views_count: 42,
                  forwards_count: 3,
                  reaction_counts: %{"👍" => 5, "❤️" => 2},
                  message: %WAWebProtobufsE2E.Message{conversation: "hi"}
                }
              ]} = Newsletter.parse_messages_reply(reply)
    end

    test "updates reply nests <messages> in <message_updates>", %{messages: messages} do
      reply = Node.new("iq", %{}, [Node.new("message_updates", %{}, [messages])])
      assert {:ok, [%Message{server_id: 101}]} = Newsletter.parse_message_updates_reply(reply)

      assert {:error, {:missing_node, "messages"}} =
               Newsletter.parse_message_updates_reply(Node.new("iq", %{}, []))

      assert {:error, {:missing_node, "messages"}} =
               Newsletter.parse_messages_reply(Node.new("iq", %{}, []))
    end

    test "update without plaintext or reactions: counts default, message nil" do
      node =
        Node.new("messages", %{}, [
          Node.new("message", %{"server_id" => "9"}, [
            Node.new("views_count", %{"count" => "1"}, nil)
          ])
        ])

      assert [
               %Message{
                 server_id: 9,
                 views_count: 1,
                 forwards_count: 0,
                 reaction_counts: nil,
                 message: nil,
                 timestamp: nil
               }
             ] =
               Newsletter.parse_messages(node)
    end

    test "undecodable plaintext leaves message nil and logs" do
      node =
        Node.new("messages", %{}, [
          Node.new("message", %{}, [Node.new("plaintext", %{}, <<255, 255, 255>>)])
        ])

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert [%Message{message: nil}] = Newsletter.parse_messages(node)
        end)

      assert log =~ "failed to unmarshal newsletter message"
    end
  end

  # notification.go:414 / :443
  describe "channel push notifications" do
    defp msg_node do
      plain = WAWebProtobufsE2E.Message.encode(%WAWebProtobufsE2E.Message{conversation: "live"})

      Node.new("message", %{"server_id" => "7", "id" => "M7", "t" => "1700000001"}, [
        Node.new("plaintext", %{}, plain)
      ])
    end

    test "live update: messages under <messages> or straight under <live_updates>" do
      nested =
        Node.new(
          "notification",
          %{"type" => "newsletter", "from" => "123@newsletter", "t" => "1700000002"},
          [
            Node.new("live_updates", %{}, [Node.new("messages", %{}, [msg_node()])])
          ]
        )

      flat =
        Node.new("notification", %{"type" => "newsletter"}, [
          Node.new("live_updates", %{}, [msg_node()])
        ])

      assert %{jid: "123@newsletter", timestamp: 1_700_000_002, messages: [%Message{server_id: 7}]} =
               Newsletter.parse_live_update(nested)

      assert %{messages: [%Message{server_id: 7}]} = Newsletter.parse_live_update(flat)
    end

    test "mex: known kinds parsed, unknown and broken JSON skipped" do
      join =
        Jason.encode!(%{
          "data" => %{"xwa2_notify_newsletter_on_join" => %{"id" => "123@newsletter"}}
        })

      other = Jason.encode!(%{"data" => %{"xwa2_something_new" => %{}}})

      node =
        Node.new("notification", %{"type" => "mex", "t" => "1700000003"}, [
          Node.new("update", %{"op_name" => "NotificationNewsletterJoin"}, join),
          Node.new("update", %{}, other),
          Node.new("update", %{}, "not json")
        ])

      assert [
               %{
                 kind: :join,
                 data: %{"id" => "123@newsletter"},
                 op_name: "NotificationNewsletterJoin",
                 timestamp: 1_700_000_003
               }
             ] =
               Newsletter.parse_mex_notification(node)
    end
  end
end
