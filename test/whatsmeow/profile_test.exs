defmodule Whatsmeow.ProfileTest do
  use ExUnit.Case, async: true

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Profile
  alias Whatsmeow.Profile.BusinessProfile
  alias Whatsmeow.Profile.PictureInfo
  alias Whatsmeow.Types.JID

  @server %JID{user: "", server: "s.whatsapp.net"}

  # user.go:166 SetStatusMessage → newsletter.go:172 sendMexIQ
  describe "build_set_status_message_iq/2" do
    test "w:mex query carries Go's JSON byte for byte" do
      iq = Profile.build_set_status_message_iq("hello", id: "X")

      assert %Node{tag: "iq", attrs: %{"id" => "X", "type" => "get", "xmlns" => "w:mex"} = attrs} =
               iq

      assert attrs["to"] == @server
      refute Map.has_key?(attrs, "target")

      assert [%Node{tag: "query", attrs: %{"query_id" => "9152604461510864"}, content: json}] =
               iq.content

      assert json == ~s({"variables":{"input":{"text":"hello","ephemeral_duration_sec":0}}})
    end

    test "nil text, emoji and duration" do
      [%Node{content: json}] =
        Profile.build_set_status_message_iq(nil, emoji: "🙂", duration_seconds: 3600).content

      assert json ==
               ~s({"variables":{"input":{"text":null,"emoji":{"content":"🙂"},"ephemeral_duration_sec":3600}}})
    end
  end

  # newsletter.go:197-236
  describe "parse_mex_result/1" do
    test "data, graphql errors, argo, missing result" do
      ok = Node.new("iq", %{"type" => "result"}, [Node.new("result", %{}, ~s({"data":{"x":1}}))])
      assert {:ok, %{"x" => 1}} = Profile.parse_mex_result(ok)

      bad =
        Node.new("iq", %{}, [
          Node.new("result", %{}, ~s({"data":null,"errors":[{"message":"nope"}]}))
        ])

      assert {:error, {:graphql, [%{"message" => "nope"}]}} = Profile.parse_mex_result(bad)

      argo = Node.new("iq", %{}, [Node.new("result", %{"format" => "argo"}, <<1, 2>>)])
      assert {:error, :argo_unsupported} = Profile.parse_mex_result(argo)

      assert {:error, {:missing_node, "result"}} = Profile.parse_mex_result(Node.new("iq", %{}, []))
    end
  end

  # user.go:549 GetProfilePictureInfo
  describe "build_get_picture_info_iq/2" do
    test "default: w:profile:picture with target, full image" do
      iq = Profile.build_get_picture_info_iq("111@s.whatsapp.net", id: "X")

      assert %{"id" => "X", "type" => "get", "xmlns" => "w:profile:picture"} = iq.attrs
      assert iq.attrs["to"] == @server
      assert iq.attrs["target"] == %JID{user: "111", server: "s.whatsapp.net"}

      assert [
               %Node{
                 tag: "picture",
                 attrs: %{"query" => "url", "type" => "image"} = a,
                 content: nil
               }
             ] =
               iq.content

      assert map_size(a) == 2
    end

    test "preview, existing id, invite, common gid, persona, tctoken" do
      gid = JID.parse!("123-456@g.us")

      iq =
        Profile.build_get_picture_info_iq("111@s.whatsapp.net",
          preview?: true,
          existing_id: "99",
          invite_code: "INV",
          common_gid: gid,
          persona_id: "P",
          tc_token: <<9, 9>>
        )

      assert [%Node{tag: "picture", attrs: attrs, content: [tc]}] = iq.content

      assert attrs == %{
               "query" => "url",
               "type" => "preview",
               "id" => "99",
               "invite" => "INV",
               "common_gid" => gid,
               "persona_id" => "P"
             }

      assert %Node{tag: "tctoken", attrs: %{}, content: <<9, 9>>} = tc
    end

    test "community: w:g2 to the parent, <pictures> wrapper, no target" do
      parent = JID.parse!("123-456@g.us")
      iq = Profile.build_get_picture_info_iq(parent, community?: true, id: "X")

      assert %{"type" => "get", "xmlns" => "w:g2"} = iq.attrs
      assert iq.attrs["to"] == parent
      refute Map.has_key?(iq.attrs, "target")

      assert [
               %Node{
                 tag: "pictures",
                 content: [
                   %Node{
                     tag: "picture",
                     attrs: %{"query" => "url", "type" => "image", "parent_group_jid" => ^parent}
                   }
                 ]
               }
             ] = iq.content
    end
  end

  describe "parse_picture_info/2" do
    defp reply(picture), do: Node.new("iq", %{"type" => "result"}, [picture])

    test "reads url, id, type, direct_path and decodes the hash" do
      resp =
        reply(
          Node.new("picture", %{
            "id" => "1700",
            "url" => "https://pps.whatsapp.net/v/x.jpg",
            "type" => "image",
            "direct_path" => "/v/x.jpg",
            "hash" => Base.encode64("abc")
          })
        )

      assert {:ok,
              %PictureInfo{
                id: "1700",
                url: "https://pps.whatsapp.net/v/x.jpg",
                type: "image",
                direct_path: "/v/x.jpg",
                hash: "abc"
              }} = Profile.parse_picture_info(resp)
    end

    test "304 is unchanged, 204 is not set, a missing picture depends on existing_id" do
      assert {:ok, nil} =
               Profile.parse_picture_info(reply(Node.new("picture", %{"status" => "304"})))

      assert {:error, :profile_picture_not_set} =
               Profile.parse_picture_info(reply(Node.new("picture", %{"status" => "204"})))

      empty = Node.new("iq", %{}, [])
      assert {:ok, nil} = Profile.parse_picture_info(empty, existing_id: "1")
      assert {:error, {:missing_node, "picture"}} = Profile.parse_picture_info(empty)
    end

    test "community replies are unwrapped from <pictures>" do
      resp = reply(Node.new("pictures", %{}, [Node.new("picture", %{"id" => "7"})]))
      assert {:ok, %PictureInfo{id: "7"}} = Profile.parse_picture_info(resp, community?: true)

      assert {:error, {:missing_node, "pictures"}} =
               Profile.parse_picture_info(Node.new("iq", %{}, []), community?: true)
    end
  end

  # group.go:325 SetGroupPhoto (own picture = no target)
  describe "build_set_picture_iq/3" do
    test "own picture: no target, <picture type=image>JPEG</picture>" do
      iq = Profile.build_set_picture_iq(nil, <<0xFF, 0xD8>>, id: "X")

      assert %{"id" => "X", "type" => "set", "xmlns" => "w:profile:picture"} = iq.attrs
      assert iq.attrs["to"] == @server
      refute Map.has_key?(iq.attrs, "target")

      assert [%Node{tag: "picture", attrs: %{"type" => "image"}, content: <<0xFF, 0xD8>>}] =
               iq.content
    end

    test "group photo targets the group; nil removes with an empty IQ" do
      group = JID.parse!("123-456@g.us")
      iq = Profile.build_set_picture_iq(group, nil, id: "X")
      assert iq.attrs["target"] == group
      assert iq.content == nil
    end

    test "parse_set_picture_result/1" do
      ok = Node.new("iq", %{"type" => "result"}, [Node.new("picture", %{"id" => "1701"})])
      assert {:ok, "1701"} = Profile.parse_set_picture_result(ok)

      assert {:error, :missing_picture_id} =
               Profile.parse_set_picture_result(Node.new("iq", %{}, []))
    end
  end

  # user.go:445 GetBusinessProfile / user.go:386 parseBusinessProfile
  describe "business profile" do
    test "build_get_business_profile_iq/2" do
      iq = Profile.build_get_business_profile_iq("111@s.whatsapp.net", id: "X")

      assert %{"id" => "X", "type" => "get", "xmlns" => "w:biz"} = iq.attrs
      assert iq.attrs["to"] == @server

      assert [
               %Node{
                 tag: "business_profile",
                 attrs: %{"v" => "244"},
                 content: [
                   %Node{tag: "profile", attrs: %{"jid" => %JID{user: "111"}}, content: nil}
                 ]
               }
             ] = iq.content
    end

    test "parse_business_profile/1 on a server-shaped reply" do
      node =
        Node.new("business_profile", %{}, [
          Node.new("profile", %{"jid" => JID.parse!("111@s.whatsapp.net")}, [
            Node.new("address", %{}, "1 Nile St"),
            Node.new("email", %{}, "a@b.co"),
            Node.new("business_hours", %{"timezone" => "Africa/Cairo"}, [
              Node.new("business_hours_config", %{
                "day_of_week" => "sun",
                "mode" => "specific_hours",
                "open_time" => "540",
                "close_time" => "1020"
              }),
              Node.new("other", %{})
            ]),
            Node.new("categories", %{}, [Node.new("category", %{"id" => "42"}, "Shop")]),
            Node.new("profile_options", %{}, [Node.new("commerce_experience", %{}, "catalog")])
          ])
        ])

      assert {:ok,
              %BusinessProfile{
                jid: %JID{user: "111"},
                address: "1 Nile St",
                email: "a@b.co",
                business_hours_time_zone: "Africa/Cairo",
                business_hours: [
                  %{
                    day_of_week: "sun",
                    mode: "specific_hours",
                    open_time: "540",
                    close_time: "1020"
                  }
                ],
                categories: [%{id: "42", name: "Shop"}],
                profile_options: %{"commerce_experience" => "catalog"}
              }} = Profile.parse_business_profile(node)
    end

    test "no jid is an error, as in Go" do
      assert {:error, :missing_jid} =
               Profile.parse_business_profile(Node.new("business_profile", %{}, []))
    end
  end
end
