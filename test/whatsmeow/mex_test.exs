defmodule Whatsmeow.MexTest do
  use ExUnit.Case, async: true

  alias Jason.OrderedObject
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Mex
  alias Whatsmeow.Types.JID

  # newsletter.go:172-194 sendMexIQ
  describe "build_query_iq/3" do
    test "iq w:mex get to the server, query_id attr, {\"variables\":…} JSON" do
      iq = Mex.build_query_iq("123", %{"b" => 1, "a" => %{"d" => true, "c" => nil}}, id: "Q")

      assert %Node{
               tag: "iq",
               attrs: %{"id" => "Q", "xmlns" => "w:mex", "type" => "get", "to" => to} = attrs
             } = iq

      assert to == %JID{user: "", server: "s.whatsapp.net"}
      assert map_size(attrs) == 4
      assert [%Node{tag: "query", attrs: %{"query_id" => "123"}, content: json}] = iq.content
      # Go's json.Marshal sorts map[string]any keys at every level.
      assert json == ~s({"variables":{"a":{"c":null,"d":true},"b":1}})
    end

    test "an OrderedObject (a Go struct) keeps its field order; empty map is {}" do
      [%Node{content: json}] =
        Mex.build_query_iq("1", OrderedObject.new([{"z", 1}, {"a", 2}])).content

      assert json == ~s({"variables":{"z":1,"a":2}})

      [%Node{content: empty}] = Mex.build_query_iq("1", %{}).content
      assert empty == ~s({"variables":{}})
    end
  end

  # newsletter.go:198-236
  describe "parse_result/1" do
    test "data, graphql errors, argo, missing result" do
      ok = Node.new("iq", %{"type" => "result"}, [Node.new("result", %{}, ~s({"data":{"x":1}}))])
      assert {:ok, %{"x" => 1}} = Mex.parse_result(ok)

      bad =
        Node.new("iq", %{}, [
          Node.new(
            "result",
            %{},
            ~s({"data":null,"errors":[{"message":"nope","extensions":{"error_code":400,"severity":"CRITICAL"}}]})
          )
        ])

      assert {:error, {:graphql, [%{"message" => "nope", "extensions" => %{"error_code" => 400}}]}} =
               Mex.parse_result(bad)

      argo = Node.new("iq", %{}, [Node.new("result", %{"format" => "argo"}, <<1, 2>>)])
      assert {:error, :argo_unsupported} = Mex.parse_result(argo)

      assert {:error, {:missing_node, "result"}} = Mex.parse_result(Node.new("iq", %{}, []))

      assert {:error, :unexpected_mex_content} =
               Mex.parse_result(Node.new("iq", %{}, [Node.new("result")]))

      assert {:error, {:bad_json, _}} =
               Mex.parse_result(Node.new("iq", %{}, [Node.new("result", %{}, "{")]))
    end
  end
end
