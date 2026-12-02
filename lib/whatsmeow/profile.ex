defmodule Whatsmeow.Profile do
  @moduledoc """
  Profile IQs: our About text, profile pictures (ours, a user's, a group's) and business profiles.

  Ports the profile half of `whatsmeow-main/user.go` plus `SetGroupPhoto`
  (`group.go:325`), which is also how Go sets our own picture. Pure
  `build_*_iq` / `parse_*` functions plus live wrappers over
  `Whatsmeow.Session.send_iq/3`. Another user's About text comes from
  `Whatsmeow.User.get_user_info/3` (`:status`), the same usync Go uses.
  """

  alias Jason.OrderedObject
  alias Whatsmeow.Binary.Node
  alias Whatsmeow.IQ
  alias Whatsmeow.PrivacyToken
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID

  @default_timeout 30_000
  # user.go:160 `mutationUpdateTextStatus`.
  @mutation_update_text_status "9152604461510864"

  defmodule PictureInfo do
    @moduledoc "Where to download a user's or group's picture (Go `types.ProfilePictureInfo`)."
    defstruct [:url, :id, :type, :direct_path, :hash]

    @type t :: %__MODULE__{
            url: String.t() | nil,
            id: String.t() | nil,
            type: String.t() | nil,
            direct_path: String.t() | nil,
            hash: binary() | nil
          }
  end

  defmodule BusinessProfile do
    @moduledoc "A WhatsApp Business account's public profile (Go `types.BusinessProfile`)."
    defstruct [
      :jid,
      :address,
      :email,
      :business_hours_time_zone,
      categories: [],
      profile_options: %{},
      business_hours: []
    ]

    @type t :: %__MODULE__{
            jid: Whatsmeow.Types.JID.t(),
            address: String.t() | nil,
            email: String.t() | nil,
            business_hours_time_zone: String.t() | nil,
            categories: [%{id: String.t() | nil, name: String.t() | nil}],
            profile_options: %{String.t() => String.t()},
            business_hours: [map()]
          }
  end

  # --- About (status text) ----------------------------------------------------

  # user.go:166 `SetStatusMessage` → newsletter.go:172 `sendMexIQ`: a w:mex
  # GraphQL mutation with the JSON `{"variables":{"input":SetStatusInput}}`.
  @doc "Build the `w:mex` IQ that sets our About text (`nil` clears it); opts `:emoji`, `:duration_seconds`."
  @spec build_set_status_message_iq(String.t() | nil, keyword()) :: Node.t()
  def build_set_status_message_iq(text, opts \\ []) when is_binary(text) or is_nil(text) do
    input =
      [{"text", text}]
      |> append_if(Keyword.get(opts, :emoji), &{"emoji", OrderedObject.new([{"content", &1}])})
      |> Kernel.++([{"ephemeral_duration_sec", Keyword.get(opts, :duration_seconds, 0)}])

    payload =
      Jason.encode!(
        OrderedObject.new([{"variables", OrderedObject.new([{"input", OrderedObject.new(input)}])}])
      )

    iq(opts, "w:mex", "get", nil, [
      Node.new("query", %{"query_id" => @mutation_update_text_status}, payload)
    ])
  end

  @doc "Set our About text, shown in our profile. Mirrors Go's `SetStatusMessage` (user.go:166)."
  @spec set_status_message(pid() | String.t(), String.t() | nil, keyword()) ::
          :ok | {:error, term()}
  def set_status_message(session, text, opts \\ []) do
    with {:ok, resp} <- request(session, build_set_status_message_iq(text, opts), opts),
         {:ok, _data} <- parse_mex_result(resp) do
      :ok
    end
  end

  # newsletter.go:197-236: `<result>` holds a GraphQL JSON envelope; the argo
  # binary format is rejected in Go too ("argo decoding is currently broken").
  @doc "Parse a `w:mex` reply's `<result>` JSON into `{:ok, data}`, or `{:error, {:graphql, errors}}`."
  @spec parse_mex_result(Node.t()) :: {:ok, term()} | {:error, term()}
  def parse_mex_result(%Node{} = resp) do
    case Node.get_child(resp, "result") do
      %Node{attrs: %{"format" => "argo"}} ->
        {:error, :argo_unsupported}

      %Node{content: json} when is_binary(json) ->
        decode_graphql(json)

      %Node{} ->
        {:error, :unexpected_mex_content}

      nil ->
        {:error, {:missing_node, "result"}}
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

  # --- Pictures ---------------------------------------------------------------

  # user.go:549 `GetProfilePictureInfo`. Default: `w:profile:picture` with
  # `target=jid`; `community?: true` switches to the w:g2 `<pictures>` form.
  @doc "Build the IQ asking for `jid`'s picture URL; opts mirror Go's `GetProfilePictureParams`."
  @spec build_get_picture_info_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_picture_info_iq(jid, opts \\ []) do
    {:ok, jid} = to_jid(jid)

    attrs =
      %{
        "query" => "url",
        "type" => if(Keyword.get(opts, :preview?, false), do: "preview", else: "image")
      }
      |> maybe_put("id", Keyword.get(opts, :existing_id))
      |> maybe_put("invite", Keyword.get(opts, :invite_code))

    if Keyword.get(opts, :community?, false) do
      picture = Node.new("picture", Map.put(attrs, "parent_group_jid", jid), nil)
      iq(opts, "w:g2", "get", nil, [Node.new("pictures", %{}, [picture])], jid)
    else
      attrs =
        attrs
        |> maybe_put("common_gid", Keyword.get(opts, :common_gid))
        |> maybe_put("persona_id", Keyword.get(opts, :persona_id))

      content =
        case Keyword.get(opts, :tc_token) do
          token when is_binary(token) -> [Node.new("tctoken", %{}, token)]
          _ -> nil
        end

      iq(opts, "w:profile:picture", "get", jid, [Node.new("picture", attrs, content)])
    end
  end

  @doc "Fetch `jid`'s picture info; `{:ok, nil}` when unchanged since `:existing_id`. Mirrors Go's `GetProfilePictureInfo`."
  @spec get_profile_picture_info(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, PictureInfo.t() | nil} | {:error, term()}
  def get_profile_picture_info(session, jid, opts \\ []) do
    opts = put_tc_token(session, jid, opts)

    case request(session, build_get_picture_info_iq(jid, opts), opts) do
      {:ok, resp} -> parse_picture_info(resp, opts)
      {:error, {:iq_error, 401, _}} -> {:error, :profile_picture_unauthorized}
      {:error, {:iq_error, 404, _}} -> {:error, :profile_picture_not_set}
      err -> err
    end
  end

  # user.go:627-657: status 304 = unchanged, 204 = no picture.
  @doc "Parse a picture-info reply (pass the same opts as the request) into `{:ok, %PictureInfo{} | nil}`."
  @spec parse_picture_info(Node.t(), keyword()) :: {:ok, PictureInfo.t() | nil} | {:error, term()}
  def parse_picture_info(%Node{} = resp, opts \\ []) do
    with {:ok, container} <- picture_container(resp, Keyword.get(opts, :community?, false)) do
      case Node.get_child(container, "picture") do
        %Node{} = picture -> picture_from_node(picture)
        nil -> no_picture(Keyword.get(opts, :existing_id))
      end
    end
  end

  # user.go:635-641: no <picture> after asking with an existing id means unchanged.
  defp no_picture(nil), do: {:error, {:missing_node, "picture"}}
  defp no_picture(_existing_id), do: {:ok, nil}

  defp picture_container(resp, false), do: {:ok, resp}

  defp picture_container(resp, true) do
    case Node.get_child(resp, "pictures") do
      %Node{} = pictures -> {:ok, pictures}
      nil -> {:error, {:missing_node, "pictures"}}
    end
  end

  defp picture_from_node(picture) do
    case to_int(Node.attr(picture, "status")) do
      304 ->
        {:ok, nil}

      204 ->
        {:error, :profile_picture_not_set}

      _ ->
        {:ok,
         %PictureInfo{
           id: Node.attr(picture, "id"),
           url: Node.attr(picture, "url"),
           type: Node.attr(picture, "type"),
           direct_path: Node.attr(picture, "direct_path"),
           hash: decode_hash(Node.attr(picture, "hash"))
         }}
    end
  end

  # group.go:325 `SetGroupPhoto`: `target` is the group, or absent for our own
  # picture; `nil` avatar sends an empty IQ, which removes the picture.
  @doc "Build the `w:profile:picture` set IQ for `target` (`nil` = ourselves); a `nil` JPEG removes the picture."
  @spec build_set_picture_iq(JID.t() | nil, binary() | nil, keyword()) :: Node.t()
  def build_set_picture_iq(target, jpeg, opts \\ []) when is_binary(jpeg) or is_nil(jpeg) do
    content = if jpeg, do: [Node.new("picture", %{"type" => "image"}, jpeg)], else: nil
    iq(opts, "w:profile:picture", "set", target, content)
  end

  @doc "Set our profile picture (a JPEG), or remove it with `nil`; `target:` sets a group's instead. Returns the new picture id."
  @spec set_profile_picture(pid() | String.t(), binary() | nil, keyword()) ::
          {:ok, String.t() | :removed} | {:error, term()}
  def set_profile_picture(session, jpeg, opts \\ []) do
    iq = build_set_picture_iq(Keyword.get(opts, :target), jpeg, opts)

    case request(session, iq, opts) do
      {:ok, _} when is_nil(jpeg) -> {:ok, :removed}
      {:ok, resp} -> parse_set_picture_result(resp)
      {:error, {:iq_error, 406, _}} -> {:error, :invalid_image_format}
      err -> err
    end
  end

  @doc "Read the new picture id out of a set-picture reply."
  @spec parse_set_picture_result(Node.t()) :: {:ok, String.t()} | {:error, term()}
  def parse_set_picture_result(%Node{} = resp) do
    case Node.get_child(resp, "picture") do
      %Node{attrs: %{"id" => id}} when is_binary(id) -> {:ok, id}
      _ -> {:error, :missing_picture_id}
    end
  end

  # --- Business profile -------------------------------------------------------

  # user.go:445 `GetBusinessProfile`.
  @doc "Build the `w:biz` IQ asking for `jid`'s business profile."
  @spec build_get_business_profile_iq(JID.t() | String.t(), keyword()) :: Node.t()
  def build_get_business_profile_iq(jid, opts \\ []) do
    {:ok, jid} = to_jid(jid)

    iq(opts, "w:biz", "get", nil, [
      Node.new("business_profile", %{"v" => "244"}, [Node.new("profile", %{"jid" => jid}, nil)])
    ])
  end

  @doc "Fetch a business account's profile. Mirrors Go's `GetBusinessProfile` (user.go:445)."
  @spec get_business_profile(pid() | String.t(), JID.t() | String.t(), keyword()) ::
          {:ok, BusinessProfile.t()} | {:error, term()}
  def get_business_profile(session, jid, opts \\ []) do
    with {:ok, resp} <- request(session, build_get_business_profile_iq(jid, opts), opts) do
      case Node.get_child(resp, "business_profile") do
        %Node{} = node -> parse_business_profile(node)
        nil -> {:error, {:missing_node, "business_profile"}}
      end
    end
  end

  # user.go:386 `parseBusinessProfile`.
  @doc "Parse a `<business_profile>` node into a `%BusinessProfile{}`."
  @spec parse_business_profile(Node.t()) :: {:ok, BusinessProfile.t()} | {:error, term()}
  def parse_business_profile(%Node{} = node) do
    profile = Node.get_child(node, "profile") || Node.new("profile")

    case parse_jid(Node.attr(profile, "jid")) do
      nil ->
        {:error, :missing_jid}

      jid ->
        hours = Node.get_child(profile, "business_hours") || Node.new("business_hours")

        {:ok,
         %BusinessProfile{
           jid: jid,
           address: text(Node.get_child(profile, "address")),
           email: text(Node.get_child(profile, "email")),
           business_hours_time_zone: Node.attr(hours, "timezone"),
           business_hours:
             Enum.map(Node.get_children(hours, "business_hours_config"), &hours_config/1),
           categories: categories(Node.get_child(profile, "categories")),
           profile_options: profile_options(Node.get_child(profile, "profile_options"))
         }}
    end
  end

  defp hours_config(config) do
    %{
      day_of_week: Node.attr(config, "day_of_week"),
      mode: Node.attr(config, "mode"),
      open_time: Node.attr(config, "open_time"),
      close_time: Node.attr(config, "close_time")
    }
  end

  defp categories(nil), do: []

  defp categories(node) do
    node
    |> Node.get_children("category")
    |> Enum.map(&%{id: Node.attr(&1, "id"), name: text(&1)})
  end

  defp profile_options(nil), do: %{}

  defp profile_options(node) do
    node |> Node.children() |> Map.new(&{&1.tag, text(&1) || ""})
  end

  # --- Helpers ----------------------------------------------------------------

  # request.go:117-132: `to` is always the typed server JID unless overridden;
  # `target` is added only when set.
  defp iq(opts, xmlns, type, target, content, to \\ JID.new("", JID.default_user_server())) do
    attrs =
      %{
        "id" => Keyword.get(opts, :id) || IQ.generate_id(),
        "xmlns" => xmlns,
        "type" => type,
        "to" => to
      }
      |> maybe_put("target", target)

    Node.new("iq", attrs, content)
  end

  defp request(session, iq, opts) do
    session
    |> Session.send_iq(iq, Keyword.get(opts, :timeout, @default_timeout))
    |> IQ.check()
  end

  # tctoken.go:120 `ensureTCToken`: attach the stored, unexpired trusted-contact token.
  defp put_tc_token(session, jid, opts) do
    with false <- Keyword.has_key?(opts, :tc_token),
         false <- Keyword.get(opts, :community?, false),
         {:ok, %{jid: our_jid}} when is_binary(our_jid) <- Session.get_device(session),
         {:ok, token} <- PrivacyToken.fetch(our_jid, jid) do
      Keyword.put(opts, :tc_token, token)
    else
      _ -> opts
    end
  end

  defp append_if(list, nil, _fun), do: list
  defp append_if(list, value, fun), do: list ++ [fun.(value)]

  defp decode_hash(nil), do: nil

  defp decode_hash(b64) when is_binary(b64) do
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

  defp text(%Node{content: c}) when is_binary(c), do: c
  defp text(_), do: nil

  defp to_jid(%JID{} = j), do: {:ok, j}
  defp to_jid(s) when is_binary(s), do: JID.parse(s)

  defp parse_jid(%JID{} = j), do: j

  defp parse_jid(s) when is_binary(s) do
    case JID.parse(s) do
      {:ok, j} -> j
      _ -> nil
    end
  end

  defp parse_jid(_), do: nil

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)
end
