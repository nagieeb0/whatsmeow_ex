defmodule Whatsmeow.Status do
  @moduledoc """
  Post a status (story): text, image or video to `status@broadcast`, which rides the group
  pipeline with the recipients as its members. Ports Go's `broadcast.go` + the status branch of
  `SendMessage`, and wacli's `send status` text builder.

      Whatsmeow.Status.send(session, Whatsmeow.Status.text("hi", background: 0xFF1E6E4F), recipients: jids)
      Whatsmeow.Send.send_image(session, "status@broadcast", jpeg, participants: jids ++ [own])
  """

  alias Whatsmeow.Binary.Node
  alias Whatsmeow.Session
  alias Whatsmeow.Types.JID

  @status_jid "status@broadcast"

  @doc "The status broadcast JID."
  @spec jid() :: String.t()
  def jid, do: @status_jid

  # wacli `buildStatusTextMessage`: an ExtendedTextMessage, optional ARGB background and font enum.
  @doc "A text status payload; opts `:background` (0xAARRGGBB) and `:font` (FontType atom or int)."
  @spec text(String.t(), keyword()) :: WAWebProtobufsE2E.Message.t()
  def text(body, opts \\ []) when is_binary(body) do
    %WAWebProtobufsE2E.Message{
      extendedTextMessage: %WAWebProtobufsE2E.ExtendedTextMessage{
        text: body,
        backgroundArgb: opts[:background],
        font: opts[:font]
      }
    }
  end

  # Go's `getStatusBroadcastRecipients`: a whitelist ("only share with") is the recipient list
  # itself. For "my contacts" / "contacts except", Go reads its contact store, which this library
  # does not keep, so pass `recipients:` (user JIDs) yourself. Our own JID is always added.
  @doc "Post `message` as a status; `recipients:` unless status privacy is a whitelist. `{:ok, id}`."
  @spec send(pid() | String.t(), WAWebProtobufsE2E.Message.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def send(session, %WAWebProtobufsE2E.Message{} = message, opts \\ []) do
    with {:ok, own} <- own_user(session),
         {:ok, list} <- recipients(session, opts) do
      participants = if Enum.any?(list, &(&1.user == own.user)), do: list, else: list ++ [own]

      Whatsmeow.Send.send_message(
        session,
        @status_jid,
        message,
        Keyword.put(opts, :participants, participants)
      )
    end
  end

  defp recipients(session, opts) do
    case opts[:recipients] do
      [_ | _] = jids ->
        parse_all(jids)

      _ ->
        case get_privacy(session) do
          {:ok, [%{type: "whitelist", list: [_ | _] = list} | _]} -> {:ok, list}
          {:ok, _} -> {:error, :recipients_required}
          err -> err
        end
    end
  end

  defp parse_all(jids) do
    Enum.reduce_while(jids, {:ok, []}, fn j, {:ok, acc} ->
      case Whatsmeow.Send.to_jid(j) do
        {:ok, jid} -> {:cont, {:ok, acc ++ [JID.to_non_ad(jid)]}}
        err -> {:halt, err}
      end
    end)
  end

  defp own_user(session) do
    with {:ok, %{jid: jid}} when is_binary(jid) <- Session.get_device(session),
         {:ok, own} <- JID.parse(jid) do
      {:ok, JID.to_non_ad(own)}
    else
      {:ok, _} -> {:error, :not_paired}
      err -> err
    end
  end

  # --- Privacy (Go `GetStatusPrivacy`, `broadcast.go:92`) -------------------------------

  @doc "The status-namespace `get` IQ with a bare `<privacy/>`: who sees our status."
  @spec build_get_privacy_iq(keyword()) :: Node.t()
  def build_get_privacy_iq(opts \\ []) do
    Node.new(
      "iq",
      %{
        "id" => Keyword.get_lazy(opts, :id, &Whatsmeow.IQ.generate_id/0),
        "xmlns" => "status",
        "type" => "get",
        "to" => %Whatsmeow.Types.JID{user: "", server: "s.whatsapp.net"}
      },
      [Node.new("privacy", %{}, nil)]
    )
  end

  @doc "Our status privacy lists, default first: `[%{type, default?, list: [JID]}]`."
  @spec get_privacy(pid() | String.t()) :: {:ok, [map()]} | {:error, term()}
  def get_privacy(session) do
    case session |> Session.send_iq(build_get_privacy_iq()) |> Whatsmeow.IQ.check() do
      {:ok, resp} -> {:ok, parse_privacy(resp)}
      {:error, {:iq_error, 404, _}} -> {:ok, default_privacy()}
      err -> err
    end
  end

  @doc "Parse a status privacy reply; no lists means Go's default (contacts)."
  @spec parse_privacy(Node.t()) :: [map()]
  def parse_privacy(%Node{} = resp) do
    lists =
      case Node.get_child(resp, "privacy") do
        %Node{} = p -> p |> Node.get_children("list") |> Enum.map(&parse_list/1)
        _ -> []
      end

    case Enum.split_with(lists, & &1.default?) do
      {[], []} -> default_privacy()
      {defaults, rest} -> defaults ++ rest
    end
  end

  defp parse_list(%Node{} = list) do
    users =
      list
      |> Node.get_children("user")
      |> Enum.flat_map(fn u ->
        case Whatsmeow.Send.to_jid(Node.attr(u, "jid")) do
          {:ok, j} -> [j]
          _ -> []
        end
      end)

    %{
      type: Node.attr(list, "type"),
      default?: Node.attr(list, "default") in ["true", true],
      list: users
    }
  end

  defp default_privacy, do: [%{type: "contacts", default?: true, list: []}]
end
