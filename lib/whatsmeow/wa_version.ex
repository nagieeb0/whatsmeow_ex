defmodule Whatsmeow.WAVersion do
  @moduledoc """
  Dynamic WhatsApp web client version resolver.

  WhatsApp's web app is versioned `{major, minor, client_revision}` where
  `client_revision` advances roughly weekly. The server rejects connects
  whose `ClientPayload.userAgent.appVersion` is too far out of date with
  `<stream:error code="500">` / `<failure reason="405">`, and a device that
  has not paired yet gets **no pair code at all**, so a hardcoded pin drifts
  into uselessness within days.

  ## Sources, tried in order

  `fetch/1` asks each source in turn and takes the first that yields a
  version (`sources/0`):

  1. `:web_page` — `https://web.whatsapp.com/`, the page a browser opens,
     scraped for `"client_revision":N,` (upstream Go's `GetLatestVersion`).
     Redirects are followed (at most #{5} hops): since 2026-11 the root
     answers `302 → /login/` from some networks, and the page with the
     revision is the one at the end of it.
  2. `:service_worker` — `https://web.whatsapp.com/sw.js`, which embeds the
     same field JSON-escaped (`client_revision\\":N,`).
  3. `:upstream_go` — the pin tulir/whatsmeow publishes in
     `store/clientpayload.go` (`var waVersion = WAVersionContainer{…}`).
     It trails the live revision by days, but is maintained and always
     newer than a pin compiled into a release weeks ago.
  4. `:check_update` — `https://web.whatsapp.com/check-update?version=…`.
     It names the *desktop* line (`2.24xx.N`), not `2.3000.N`, so its
     answer is used only if it is ever a `2.3000.N` version.

  Requests carry what a real Chrome sends for that kind of fetch
  (`accept`, `accept-language`, `sec-fetch-*`): without them the root
  answers `400`.

  A refresh never moves the pin **backwards**: a lagging source (the Go pin)
  answering older than what is cached keeps the cached version.

  ## Cache and status

  The version lives in `:persistent_term` under
  `#{inspect({:whatsmeow_ex, :wa_version})}`; every session constructed
  after a refresh sees it. `status/0` says when it was last refreshed, by
  which source, and how many refreshes in a row have failed — what a host
  application alerts on. Each refresh also emits
  `[:whatsmeow, :wa_version, :refresh]` telemetry with that status.

  ## Proxies

  `:proxy` takes the same spec as the WebSocket transport
  (`Whatsmeow.Transport.WebSocket.Mint.parse_proxy/1`), so the scrape leaves
  through the same egress as the session.

  ## Usage

      {:ok, version} = Whatsmeow.WAVersion.refresh()
      {:ok, version} = Whatsmeow.WAVersion.refresh(proxy: tenant_proxy_url)
      Whatsmeow.WAVersion.cached()
      #=> {2, 3000, 1056xxxxxx}

      # Before pairing: refresh only if the pin is older than a day.
      Whatsmeow.WAVersion.ensure_fresh(max_age_ms: :timer.hours(24))
  """

  require Logger

  alias Whatsmeow.Transport.WebSocket.Mint, as: MintWS

  @cache_key {:whatsmeow_ex, :wa_version}
  @status_key {:whatsmeow_ex, :wa_version_status}
  # Seen live on 2026-11-26 (web.whatsapp.com/login/ and sw.js).
  @default_version {2, 3000, 1_056_364_523}

  @sources [:web_page, :service_worker, :upstream_go, :check_update]

  @urls %{
    web_page: "https://web.whatsapp.com/",
    service_worker: "https://web.whatsapp.com/sw.js",
    upstream_go: "https://raw.githubusercontent.com/tulir/whatsmeow/main/store/clientpayload.go",
    check_update: "https://web.whatsapp.com/check-update?version={version}&platform=web"
  }

  # `"client_revision":N,` in the page; `client_revision\":N,` in sw.js.
  @client_revision_regex ~r/"?client_revision\\?"\s*:\s*(\d+)\s*,/
  @go_version_regex ~r/var\s+waVersion\s*=\s*WAVersionContainer\{\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*\}/
  @check_update_regex ~r/"currentVersion"\s*:\s*"(\d+)\.(\d+)\.(\d+)"/

  @default_timeout_ms 15_000
  @max_redirects 5
  @max_body_bytes 4_000_000
  @redirect_statuses [301, 302, 303, 307, 308]

  @user_agent "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"

  @type version :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  @type source :: :web_page | :service_worker | :upstream_go | :check_update
  @type status :: %{
          version: version(),
          source: source() | nil,
          refreshed_at: DateTime.t() | nil,
          last_attempt_at: DateTime.t() | nil,
          failures: non_neg_integer(),
          last_error: term()
        }

  @doc "Hardcoded fallback used when the cache is empty and no fetch has succeeded."
  @spec default_version() :: version()
  def default_version, do: @default_version

  @doc "The sources `fetch/1` tries, in order."
  @spec sources() :: [source()]
  def sources, do: @sources

  @doc """
  Return the currently cached version, or the hardcoded default if
  nothing has been cached yet. O(1) hashtable lookup.
  """
  @spec cached() :: version()
  def cached, do: :persistent_term.get(@cache_key, @default_version)

  @doc """
  Overwrite the cached version. Writes block briefly while the BEAM
  checks references — call sparingly (startup, slow timer), not in hot
  paths.
  """
  @spec put_cached(version()) :: version()
  def put_cached({a, b, c} = version)
      when is_integer(a) and is_integer(b) and is_integer(c) do
    :persistent_term.put(@cache_key, version)
    version
  end

  @doc "Forget the cached version and the refresh status. Mostly useful in tests."
  @spec clear_cache() :: :ok
  def clear_cache do
    _ = :persistent_term.erase(@cache_key)
    _ = :persistent_term.erase(@status_key)
    :ok
  end

  @doc """
  When the pin was last refreshed and by which source, and how many
  refreshes in a row have failed since (`failures`, with `last_error`).
  `refreshed_at` is `nil` until a refresh succeeds in this VM.
  """
  @spec status() :: status()
  def status do
    Map.put(:persistent_term.get(@status_key, initial_status()), :version, cached())
  end

  defp initial_status,
    do: %{source: nil, refreshed_at: nil, last_attempt_at: nil, failures: 0, last_error: nil}

  @doc """
  Is the pin older than `max_age_ms` (never refreshed counts as stale)?
  """
  @spec stale?(non_neg_integer(), DateTime.t()) :: boolean()
  def stale?(max_age_ms, now \\ DateTime.utc_now()) do
    case status().refreshed_at do
      nil -> true
      at -> DateTime.diff(now, at, :millisecond) > max_age_ms
    end
  end

  @doc """
  Refresh only when the pin is older than `:max_age_ms` (default a day),
  within `:budget_ms` (default 15 s) whatever the sources do. Never raises:
  `{:ok, version}` (fresh already, or refreshed) or `{:error, reason}` with
  the cache untouched. For the moment before a pairing: a device that has
  never paired is the first to be refused for an outdated client.

  Other options are passed to `refresh/1`.
  """
  @spec ensure_fresh(keyword()) :: {:ok, version()} | {:error, term()}
  def ensure_fresh(opts \\ []) do
    {max_age_ms, opts} = Keyword.pop(opts, :max_age_ms, :timer.hours(24))
    {budget_ms, opts} = Keyword.pop(opts, :budget_ms, 15_000)

    if stale?(max_age_ms) do
      task = Task.async(fn -> refresh(opts) end)

      case Task.yield(task, budget_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, result} ->
          result

        {:exit, reason} ->
          {:error, {:crashed, reason}}

        nil ->
          Logger.error(
            "[wa_version] refresh before pairing gave up after #{budget_ms}ms; " <>
              "pairing with #{format_version(cached())}"
          )

          {:error, :timeout}
      end
    else
      {:ok, cached()}
    end
  end

  @doc """
  Fetch + cache the latest version. Returns `{:ok, version}` (the version
  now cached) or `{:error, reason}`.

  Logs the source that answered and old → new. When every source fails the
  cache is **not** modified, the failure counter in `status/0` goes up and
  the reasons of all the sources are logged as an error.

  ## Options

  * `:proxy` — proxy spec (see `Whatsmeow.Transport.WebSocket.Mint.parse_proxy/1`).
  * `:timeout` — per-request receive deadline (default `#{@default_timeout_ms}` ms).
  * `:sources` — which sources to try, in order (default `sources/0`).
  * `:urls` — `%{source => url}` overriding a source's URL (tests, mirrors).
  """
  @spec refresh(keyword()) :: {:ok, version()} | {:error, term()}
  def refresh(opts \\ []) do
    before = cached()

    case fetch(opts) do
      {:ok, version, source} ->
        kept = newest(version, before)
        if kept != before, do: put_cached(kept)
        log_success(source, before, version, kept)
        record(%{source: source, refreshed_at: DateTime.utc_now(), failures: 0, last_error: nil})
        emit(:ok, %{source: source})
        {:ok, kept}

      {:error, reason} = err ->
        failures = :persistent_term.get(@status_key, initial_status()).failures + 1
        record(%{failures: failures, last_error: reason})

        Logger.error(
          "[wa_version] refresh FAILED from every source (#{failures} in a row), " <>
            "still pinned to #{format_version(before)}: #{inspect(reason)}"
        )

        emit(:error, %{reason: reason})
        err
    end
  end

  # The pin never moves backwards: `:upstream_go` trails the live revision.
  defp newest({2, 3000, new} = version, {2, 3000, old}) when new >= old, do: version
  defp newest({2, 3000, _new}, {2, 3000, _old} = before), do: before
  defp newest(version, _before), do: version

  defp log_success(source, before, fetched, kept) do
    cond do
      kept == before and fetched != before ->
        Logger.info(
          "[wa_version] #{source} answered #{format_version(fetched)}, older than the pinned " <>
            "#{format_version(before)}; kept"
        )

      kept == before ->
        Logger.info("[wa_version] #{source} confirmed #{format_version(kept)} (unchanged)")

      true ->
        Logger.warning(
          "[wa_version] #{source} moved the pin #{format_version(before)} -> #{format_version(kept)}"
        )
    end
  end

  defp record(changes) do
    current = :persistent_term.get(@status_key, initial_status())

    :persistent_term.put(
      @status_key,
      current |> Map.merge(changes) |> Map.put(:last_attempt_at, DateTime.utc_now())
    )
  end

  defp emit(result, meta) do
    status = status()

    :telemetry.execute(
      [:whatsmeow, :wa_version, :refresh],
      %{failures: status.failures},
      Map.merge(meta, %{result: result, status: status})
    )
  end

  @doc """
  Fetch the latest version without touching the cache:
  `{:ok, version}` or `{:error, reason}`. See `fetch/1`.
  """
  @spec fetch_latest(keyword()) :: {:ok, version()} | {:error, term()}
  def fetch_latest(opts \\ []) do
    case fetch(opts) do
      {:ok, version, _source} -> {:ok, version}
      {:error, _} = err -> err
    end
  end

  @doc """
  Ask each source in order; the first that yields a version wins:
  `{:ok, version, source}`, or
  `{:error, {:all_sources_failed, [{source, reason}, ...]}}`.
  """
  @spec fetch(keyword()) ::
          {:ok, version(), source()} | {:error, {:all_sources_failed, [{source(), term()}]}}
  def fetch(opts \\ []) do
    timeout = Keyword.get(opts, :timeout, @default_timeout_ms)

    opts
    |> Keyword.get(:sources, @sources)
    |> Enum.reduce_while([], fn source, failed ->
      case fetch_source(source, opts, timeout) do
        {:ok, version} ->
          {:halt, {:ok, version, source}}

        {:error, reason} ->
          Logger.debug("[wa_version] #{source} gave no version: #{inspect(reason)}")
          {:cont, [{source, reason} | failed]}
      end
    end)
    |> case do
      {:ok, _version, _source} = ok -> ok
      failed -> {:error, {:all_sources_failed, Enum.reverse(failed)}}
    end
  end

  defp fetch_source(source, opts, timeout) when source in @sources do
    url = source_url(source, opts)

    with {:ok, body} <- http_get(url, headers_for(source), opts, timeout) do
      parse(source, body)
    end
  rescue
    e in ArgumentError -> reraise e, __STACKTRACE__
    e -> {:error, {:exception, Exception.message(e)}}
  end

  defp fetch_source(source, _opts, _timeout), do: {:error, {:unknown_source, source}}

  @doc false
  def source_url(source, opts) do
    urls = Keyword.get(opts, :urls, %{})

    url =
      case Map.fetch(urls, source) do
        {:ok, url} -> url
        :error -> legacy_url(source, opts) || Map.fetch!(@urls, source)
      end

    String.replace(url, "{version}", format_version(cached()))
  end

  # `host:`/`port:`/`scheme:`/`path:` predate the other sources: they address
  # the page.
  defp legacy_url(:web_page, opts) do
    if Enum.any?([:host, :port, :scheme, :path], &Keyword.has_key?(opts, &1)) do
      scheme = Keyword.get(opts, :scheme, :https)
      port = Keyword.get(opts, :port, if(scheme == :http, do: 80, else: 443))

      "#{scheme}://#{Keyword.get(opts, :host, "web.whatsapp.com")}:#{port}#{Keyword.get(opts, :path, "/")}"
    end
  end

  defp legacy_url(_source, _opts), do: nil

  # --- parsers -------------------------------------------------------------

  @doc """
  Parse a source's body into a version. `:web_page` and `:service_worker`
  read the client revision (`parse_revision/1`); `:upstream_go` the Go
  pin; `:check_update` its `currentVersion` when it is a `2.3000.N` one.
  """
  @spec parse(source(), binary()) :: {:ok, version()} | {:error, term()}
  def parse(source, body) when source in [:web_page, :service_worker] do
    with {:ok, revision} <- parse_revision(body), do: {:ok, {2, 3000, revision}}
  end

  def parse(:upstream_go, body) do
    case Regex.run(@go_version_regex, body) do
      [_, a, b, c] -> to_web_version(a, b, c)
      _ -> {:error, :version_not_found}
    end
  end

  def parse(:check_update, body) do
    case Regex.run(@check_update_regex, body) do
      [_, a, b, c] -> to_web_version(a, b, c)
      _ -> {:error, :version_not_found}
    end
  end

  defp to_web_version(a, b, c) do
    case {String.to_integer(a), String.to_integer(b), String.to_integer(c)} do
      {2, 3000, rev} when rev > 0 -> {:ok, {2, 3000, rev}}
      other -> {:error, {:not_a_web_version, format_version(other)}}
    end
  end

  @doc """
  Extract the client revision from a raw HTML/JS body — `"client_revision":N,`
  or its JSON-escaped form `client_revision\\":N,`.
  """
  @spec parse_revision(binary()) :: {:ok, pos_integer()} | {:error, :revision_not_found}
  def parse_revision(body) when is_binary(body) do
    case Regex.run(@client_revision_regex, body) do
      [_, rev_str] ->
        case Integer.parse(rev_str) do
          {n, _} when n > 0 -> {:ok, n}
          _ -> {:error, :revision_not_found}
        end

      _ ->
        {:error, :revision_not_found}
    end
  end

  # --- HTTP (Mint) ---------------------------------------------------------

  defp http_get(url, headers, opts, timeout, hops \\ 0) do
    uri = URI.parse(url)

    case request(uri, headers, opts, timeout) do
      {:ok, 200, _headers, body} ->
        {:ok, body}

      {:ok, status, resp_headers, _body} when status in @redirect_statuses ->
        case location(resp_headers) do
          nil ->
            {:error, {:http_status, status}}

          _location when hops >= @max_redirects ->
            {:error, {:too_many_redirects, url}}

          location ->
            next = uri |> URI.merge(location) |> URI.to_string()
            Logger.debug("[wa_version] #{status} #{url} -> #{next}")
            http_get(next, headers, opts, timeout, hops + 1)
        end

      {:ok, status, _headers, _body} ->
        {:error, {:http_status, status}}

      {:error, _} = err ->
        err
    end
  end

  defp location(headers) do
    Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == "location", do: v end)
  end

  defp request(%URI{scheme: scheme_str, host: host, port: port} = uri, headers, opts, timeout)
       when scheme_str in ["http", "https"] and is_binary(host) do
    scheme = String.to_existing_atom(scheme_str)
    path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")
    host_header = if port in [80, 443], do: host, else: "#{host}:#{port}"

    with {:ok, conn} <- Mint.HTTP.connect(scheme, host, port, build_connect_opts(opts)),
         {:ok, conn, ref} <-
           Mint.HTTP.request(conn, "GET", path, [{"host", host_header} | headers], nil) do
      drain(conn, ref, %{status: nil, headers: [], body: ""}, deadline(timeout))
    end
  end

  defp request(uri, _headers, _opts, _timeout), do: {:error, {:bad_url, URI.to_string(uri)}}

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp drain(conn, ref, acc, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      message ->
        case Mint.HTTP.stream(conn, message) do
          {:ok, conn, responses} ->
            case collect(responses, ref, acc) do
              {:done, acc} ->
                _ = Mint.HTTP.close(conn)
                {:ok, acc.status, acc.headers, acc.body}

              {:continue, acc} when byte_size(acc.body) > @max_body_bytes ->
                _ = Mint.HTTP.close(conn)
                {:error, :body_too_large}

              {:continue, acc} ->
                drain(conn, ref, acc, deadline)
            end

          {:error, conn, reason, _resp} ->
            _ = Mint.HTTP.close(conn)
            {:error, reason}

          :unknown ->
            drain(conn, ref, acc, deadline)
        end
    after
      left ->
        _ = Mint.HTTP.close(conn)
        {:error, :timeout}
    end
  end

  defp collect([], _ref, acc), do: {:continue, acc}

  defp collect([{:status, ref, code} | rest], ref, acc),
    do: collect(rest, ref, %{acc | status: code})

  defp collect([{:headers, ref, h} | rest], ref, acc),
    do: collect(rest, ref, %{acc | headers: acc.headers ++ h})

  defp collect([{:data, ref, chunk} | rest], ref, acc),
    do: collect(rest, ref, %{acc | body: acc.body <> chunk})

  defp collect([{:done, ref} | _rest], ref, acc), do: {:done, acc}
  defp collect([_ | rest], ref, acc), do: collect(rest, ref, acc)

  defp build_connect_opts(opts) do
    base = [protocols: [:http1]]

    case Keyword.get(opts, :proxy) do
      nil ->
        base

      spec ->
        case MintWS.parse_proxy(spec) do
          {:ok, proxy_opts} ->
            Keyword.merge(base, proxy_opts)

          {:error, reason} ->
            # Hand back a clearer error than Mint's generic failure later.
            raise ArgumentError, "invalid :proxy spec (#{inspect(reason)}): #{inspect(spec)}"
        end
    end
  end

  # What Chrome sends for each kind of fetch. The root answers 400 to a
  # request without the `sec-fetch-*` set.
  @common [
    {"user-agent", @user_agent},
    {"accept-language", "en-US,en;q=0.9"},
    {"sec-ch-ua", ~s|"Google Chrome";v="143", "Chromium";v="143", "Not A(Brand";v="24"|},
    {"sec-ch-ua-mobile", "?0"},
    {"sec-ch-ua-platform", ~s|"Linux"|},
    {"connection", "close"}
  ]

  @doc false
  def headers_for(:web_page) do
    [
      {"accept",
       "text/html,application/xhtml+xml,application/xml;q=0.9,image/avif,image/webp,image/apng,*/*;q=0.8,application/signed-exchange;v=b3;q=0.7"},
      {"sec-fetch-dest", "document"},
      {"sec-fetch-mode", "navigate"},
      {"sec-fetch-site", "none"},
      {"sec-fetch-user", "?1"},
      {"upgrade-insecure-requests", "1"}
      | @common
    ]
  end

  def headers_for(:service_worker) do
    [
      {"accept", "*/*"},
      {"service-worker", "script"},
      {"sec-fetch-dest", "serviceworker"},
      {"sec-fetch-mode", "same-origin"},
      {"sec-fetch-site", "same-origin"}
      | @common
    ]
  end

  def headers_for(:check_update) do
    [
      {"accept", "*/*"},
      {"sec-fetch-dest", "empty"},
      {"sec-fetch-mode", "cors"},
      {"sec-fetch-site", "same-origin"}
      | @common
    ]
  end

  def headers_for(:upstream_go) do
    [{"accept", "text/plain"}, {"user-agent", "whatsmeow_ex"}, {"connection", "close"}]
  end

  defp format_version({a, b, c}), do: "#{a}.#{b}.#{c}"
end
