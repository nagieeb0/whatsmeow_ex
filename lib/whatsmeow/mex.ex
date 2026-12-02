defmodule Whatsmeow.Mex do
  @moduledoc "`w:mex` GraphQL-over-IQ requests: the query IQ, its JSON reply, and the live round trip (Go `sendMexIQ`)."

  alias Jason.OrderedObject
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.IQ
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID

  @default_timeout 30_000

  # newsletter.go:172-194 `sendMexIQ`: `<iq xmlns="w:mex" type="get" to=s.whatsapp.net>
  # <query query_id=…>{"variables":…}</query></iq>`. Go marshals `map[string]any`
  # variables with sorted keys, so plain maps are encoded sorted here too;
  # an `OrderedObject` (a Go struct's field order) is kept as given.
  @doc "Build the `w:mex` IQ running GraphQL `query_id` with `variables`; opts `:id`."
  @spec build_query_iq(String.t(), term(), keyword()) :: Node.t()
  def build_query_iq(query_id, variables, opts \\ []) when is_binary(query_id) do
    payload = Jason.encode!(OrderedObject.new([{"variables", sorted(variables)}]))

    Node.new(
      "iq",
      %{
        "id" => Keyword.get(opts, :id) || IQ.generate_id(),
        "xmlns" => "w:mex",
        "type" => "get",
        "to" => JID.new("", JID.default_user_server())
      },
      [Node.new("query", %{"query_id" => query_id}, payload)]
    )
  end

  # newsletter.go:198-236: `<result>` holds a GraphQL JSON envelope `{data, errors}`;
  # the argo binary format is rejected in Go too ("argo decoding is currently broken").
  @doc "Parse a `w:mex` reply's `<result>` JSON into `{:ok, data}`, or `{:error, {:graphql, errors}}`."
  @spec parse_result(Node.t()) :: {:ok, term()} | {:error, term()}
  def parse_result(%Node{} = resp) do
    case Node.get_child(resp, "result") do
      %Node{attrs: %{"format" => "argo"}} -> {:error, :argo_unsupported}
      %Node{content: json} when is_binary(json) -> decode_graphql(json)
      %Node{} -> {:error, :unexpected_mex_content}
      nil -> {:error, {:missing_node, "result"}}
    end
  end

  @doc "Run a `w:mex` query on `session` and return its GraphQL `data`. Mirrors Go's `sendMexIQ` (newsletter.go:172)."
  @spec query(pid() | String.t(), String.t(), term(), keyword()) :: {:ok, term()} | {:error, term()}
  def query(session, query_id, variables, opts \\ []) do
    iq = build_query_iq(query_id, variables, opts)

    with {:ok, resp} <-
           session
           |> Session.send_iq(iq, Keyword.get(opts, :timeout, @default_timeout))
           |> IQ.check() do
      parse_result(resp)
    end
  end

  defp decode_graphql(json) do
    case Jason.decode(json) do
      {:ok, %{"errors" => [_ | _] = errors}} -> {:error, {:graphql, errors}}
      {:ok, envelope} when is_map(envelope) -> {:ok, Map.get(envelope, "data")}
      {:ok, _} -> {:error, :unexpected_mex_content}
      {:error, reason} -> {:error, {:bad_json, reason}}
    end
  end

  defp sorted(%OrderedObject{} = obj), do: obj
  defp sorted(%_{} = struct), do: struct

  defp sorted(map) when is_map(map) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map(fn {k, v} -> {k, sorted(v)} end)
    |> OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(other), do: other
end
