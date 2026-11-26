defmodule Whatsmeow.WAVersionTest do
  # NOT async — `:persistent_term` is global state and concurrent tests
  # would race each other.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Whatsmeow.WAVersion

  # Recorded from the live hosts on 2026-11-26 (see each file).
  @fixtures "test/fixtures/wa_version"
  defp fixture(name), do: File.read!(Path.join(@fixtures, name))

  setup do
    # Each test starts from a known cache state.
    WAVersion.clear_cache()
    on_exit(fn -> WAVersion.clear_cache() end)
    :ok
  end

  describe "parse_revision/1" do
    test "extracts revision from a representative HTML snippet" do
      html = ~s|<html>...{"foo":"bar","client_revision":1057981,"baz":42}...</html>|
      assert {:ok, 1_057_981} = WAVersion.parse_revision(html)
    end

    test "matches even when surrounded by JS minification noise" do
      html =
        ~s|var c={"WA_BUILD":42,"client_revision":99999999,"BUILD_HASH":"abc"};window.AppConfig=c;|

      assert {:ok, 99_999_999} = WAVersion.parse_revision(html)
    end

    test "matches the JSON-escaped form sw.js embeds" do
      assert {:ok, 42} = WAVersion.parse_revision(~S|{\"client_revision\":42,\"x\":1}|)
    end

    test "returns :revision_not_found when the field is missing" do
      assert {:error, :revision_not_found} = WAVersion.parse_revision("hello world")
      assert {:error, :revision_not_found} = WAVersion.parse_revision("")
    end

    test "returns :revision_not_found when the value is non-numeric" do
      assert {:error, :revision_not_found} =
               WAVersion.parse_revision(~s|"client_revision":"oops",|)
    end
  end

  describe "parse/2 on the recorded fixtures" do
    test "the page /login/ serves after the root's 302" do
      assert {:ok, {2, 3000, 1_056_364_523}} =
               WAVersion.parse(:web_page, fixture("login_page.html"))
    end

    test "sw.js" do
      assert {:ok, {2, 3000, 1_056_364_523}} =
               WAVersion.parse(:service_worker, fixture("sw.js"))
    end

    test "upstream Go's store/clientpayload.go" do
      assert {:ok, {2, 3000, 1_054_751_086}} =
               WAVersion.parse(:upstream_go, fixture("upstream_clientpayload.go.txt"))
    end

    test "check-update names the desktop line, which is not a web version" do
      assert {:error, {:not_a_web_version, "2.2413.51"}} =
               WAVersion.parse(:check_update, fixture("check_update.json"))
    end

    test "check-update is used when it answers a 2.3000 version" do
      assert {:ok, {2, 3000, 1_060_000_000}} =
               WAVersion.parse(:check_update, ~s|{"currentVersion":"2.3000.1060000000"}|)
    end

    test "the 400 page a bare request gets has no revision" do
      assert {:error, :revision_not_found} =
               WAVersion.parse(:web_page, fixture("bare_request_400.html"))
    end
  end

  describe ":persistent_term cache" do
    test "cached/0 returns the default when nothing is cached" do
      assert WAVersion.cached() == WAVersion.default_version()
    end

    test "put_cached/1 round-trips" do
      WAVersion.put_cached({2, 3000, 1_999_999})
      assert WAVersion.cached() == {2, 3000, 1_999_999}
    end

    test "clear_cache/0 reverts to default" do
      WAVersion.put_cached({2, 3000, 12_345})
      assert WAVersion.cached() == {2, 3000, 12_345}

      WAVersion.clear_cache()
      assert WAVersion.cached() == WAVersion.default_version()
    end

    test "refresh/1 does NOT touch the cache on fetch failure" do
      # Point at a closed loopback port to force a connect error.
      WAVersion.put_cached({2, 3000, 7777})

      result =
        WAVersion.fetch_latest(
          host: "127.0.0.1",
          port: 1,
          scheme: :http,
          sources: [:web_page],
          timeout: 500
        )

      assert match?({:error, _}, result)
      # Cache survives.
      assert WAVersion.cached() == {2, 3000, 7777}
    end
  end

  describe "ClientPayload integration" do
    test "Whatsmeow.ClientPayload.wa_version/0 reflects the cached value" do
      WAVersion.put_cached({2, 3000, 8_675_309})
      assert Whatsmeow.ClientPayload.wa_version() == {2, 3000, 8_675_309}
    end

    test "wa_version_hash/0 recomputes when the cache changes" do
      WAVersion.put_cached({2, 3000, 1})
      h1 = Whatsmeow.ClientPayload.wa_version_hash()

      WAVersion.put_cached({2, 3000, 2})
      h2 = Whatsmeow.ClientPayload.wa_version_hash()

      assert h1 != h2
      assert byte_size(h1) == 16
      assert byte_size(h2) == 16
    end
  end

  # Every source on one Bypass: `/` the page, `/sw.js`, `/go` the Go file,
  # `/check-update`.
  defp urls(bypass) do
    base = "http://127.0.0.1:#{bypass.port}"

    %{
      web_page: base <> "/",
      service_worker: base <> "/sw.js",
      upstream_go: base <> "/go",
      check_update: base <> "/check-update?version={version}&platform=web"
    }
  end

  defp opts(bypass, extra \\ []), do: [urls: urls(bypass), timeout: 2_000] ++ extra

  defp respond(bypass, path, status, body, headers \\ []) do
    Bypass.expect_once(bypass, "GET", path, fn conn ->
      conn
      |> Plug.Conn.merge_resp_headers(headers)
      |> Plug.Conn.resp(status, body)
    end)
  end

  # The root's 302 as production saw it (`root_302.headers`).
  defp redirect_to_login(bypass) do
    "location: " <> location =
      fixture("root_302.headers")
      |> String.split("\n")
      |> Enum.find(&String.starts_with?(&1, "location: "))

    respond(bypass, "/", 302, "", [{"location", URI.parse(location).path}])
  end

  describe "fetch/1 — the page" do
    setup do: %{bypass: Bypass.open()}

    test "follows the root's 302 to /login/ and reads the revision there", %{bypass: bypass} do
      redirect_to_login(bypass)
      respond(bypass, "/login/", 200, fixture("login_page.html"))

      assert {:ok, {2, 3000, 1_056_364_523}, :web_page} = WAVersion.fetch(opts(bypass))
    end

    test "sends the headers a browser sends for a page", %{bypass: bypass} do
      Bypass.expect_once(bypass, "GET", "/", fn conn ->
        header = &(conn |> Plug.Conn.get_req_header(&1) |> List.first())
        assert header.("sec-fetch-mode") == "navigate"
        assert header.("sec-fetch-dest") == "document"
        assert header.("sec-fetch-site") == "none"
        assert header.("accept-language") =~ "en-US"
        assert header.("accept") =~ "text/html"
        assert header.("user-agent") =~ "Chrome/"
        Plug.Conn.resp(conn, 200, ~s|"client_revision":5,|)
      end)

      assert {:ok, {2, 3000, 5}, :web_page} = WAVersion.fetch(opts(bypass, sources: [:web_page]))
    end

    test "a redirect loop is bounded", %{bypass: bypass} do
      Bypass.expect(bypass, "GET", "/", fn conn ->
        conn |> Plug.Conn.put_resp_header("location", "/") |> Plug.Conn.resp(302, "")
      end)

      assert {:error, {:all_sources_failed, [web_page: {:too_many_redirects, _}]}} =
               WAVersion.fetch(opts(bypass, sources: [:web_page]))
    end

    test "a non-200 is reported with its status", %{bypass: bypass} do
      respond(bypass, "/", 503, "")

      assert {:error, {:all_sources_failed, [web_page: {:http_status, 503}]}} =
               WAVersion.fetch(opts(bypass, sources: [:web_page]))
    end
  end

  describe "fetch/1 — the fallbacks, in order" do
    setup do: %{bypass: Bypass.open()}

    test "the page answering 400 falls to sw.js", %{bypass: bypass} do
      respond(bypass, "/", 400, fixture("bare_request_400.html"))

      Bypass.expect_once(bypass, "GET", "/sw.js", fn conn ->
        assert Plug.Conn.get_req_header(conn, "sec-fetch-dest") == ["serviceworker"]
        Plug.Conn.resp(conn, 200, fixture("sw.js"))
      end)

      assert {:ok, {2, 3000, 1_056_364_523}, :service_worker} = WAVersion.fetch(opts(bypass))
    end

    test "a page without a revision falls to sw.js too", %{bypass: bypass} do
      respond(bypass, "/", 200, "<html>no revision</html>")
      respond(bypass, "/sw.js", 200, fixture("sw.js"))

      assert {:ok, {2, 3000, 1_056_364_523}, :service_worker} = WAVersion.fetch(opts(bypass))
    end

    test "both web.whatsapp.com sources failing falls to upstream Go's pin", %{bypass: bypass} do
      redirect_to_login(bypass)
      respond(bypass, "/login/", 400, fixture("bare_request_400.html"))
      respond(bypass, "/sw.js", 403, "")
      respond(bypass, "/go", 200, fixture("upstream_clientpayload.go.txt"))

      assert {:ok, {2, 3000, 1_054_751_086}, :upstream_go} = WAVersion.fetch(opts(bypass))
    end

    test "check-update is last, asked with the current pin", %{bypass: bypass} do
      WAVersion.put_cached({2, 3000, 1_000})
      respond(bypass, "/", 500, "")
      respond(bypass, "/sw.js", 500, "")
      respond(bypass, "/go", 404, "")

      Bypass.expect_once(bypass, "GET", "/check-update", fn conn ->
        assert conn.query_string == "version=2.3000.1000&platform=web"
        Plug.Conn.resp(conn, 200, ~s|{"currentVersion":"2.3000.1060000000"}|)
      end)

      assert {:ok, {2, 3000, 1_060_000_000}, :check_update} = WAVersion.fetch(opts(bypass))
    end

    test "every source failing names each reason", %{bypass: bypass} do
      respond(bypass, "/", 302, "", [{"location", "/login/"}])
      respond(bypass, "/login/", 400, fixture("bare_request_400.html"))
      respond(bypass, "/sw.js", 200, "nothing here")
      respond(bypass, "/go", 500, "")
      respond(bypass, "/check-update", 200, fixture("check_update.json"))

      assert {:error,
              {:all_sources_failed,
               [
                 web_page: {:http_status, 400},
                 service_worker: :revision_not_found,
                 upstream_go: {:http_status, 500},
                 check_update: {:not_a_web_version, "2.2413.51"}
               ]}} = WAVersion.fetch(opts(bypass))
    end
  end

  describe "refresh/1" do
    setup do: %{bypass: Bypass.open()}

    test "caches, logs the source and old -> new, and records the status", %{bypass: bypass} do
      WAVersion.put_cached({2, 3000, 1_000})
      redirect_to_login(bypass)
      respond(bypass, "/login/", 200, fixture("login_page.html"))

      log =
        capture_log(fn ->
          assert {:ok, {2, 3000, 1_056_364_523}} = WAVersion.refresh(opts(bypass))
        end)

      assert log =~ "web_page moved the pin 2.3000.1000 -> 2.3000.1056364523"
      assert WAVersion.cached() == {2, 3000, 1_056_364_523}

      assert %{source: :web_page, failures: 0, refreshed_at: %DateTime{}} = WAVersion.status()
      refute WAVersion.stale?(:timer.hours(24))
    end

    test "never moves the pin backwards for a lagging source", %{bypass: bypass} do
      WAVersion.put_cached({2, 3000, 1_056_364_523})

      respond(bypass, "/go", 200, fixture("upstream_clientpayload.go.txt"))

      assert {:ok, {2, 3000, 1_056_364_523}} =
               WAVersion.refresh(opts(bypass, sources: [:upstream_go]))

      assert WAVersion.cached() == {2, 3000, 1_056_364_523}
    end

    test "every source failing is an error, counted, cache untouched", %{bypass: bypass} do
      WAVersion.put_cached({2, 3000, 1111})
      Bypass.expect(bypass, fn conn -> Plug.Conn.resp(conn, 502, "") end)

      log =
        capture_log(fn ->
          assert {:error, {:all_sources_failed, failed}} = WAVersion.refresh(opts(bypass))
          assert Keyword.keys(failed) == WAVersion.sources()
          assert {:error, _} = WAVersion.refresh(opts(bypass))
        end)

      assert log =~ "[error]"
      assert log =~ "refresh FAILED from every source (2 in a row)"
      assert WAVersion.cached() == {2, 3000, 1111}

      assert %{failures: 2, refreshed_at: nil, last_error: {:all_sources_failed, _}} =
               WAVersion.status()
    end

    test "a success resets the failure count", %{bypass: bypass} do
      respond(bypass, "/", 500, "")

      capture_log(fn -> WAVersion.refresh(opts(bypass, sources: [:web_page])) end)
      assert WAVersion.status().failures == 1

      respond(bypass, "/", 200, ~s|"client_revision":2000000000,|)
      capture_log(fn -> WAVersion.refresh(opts(bypass, sources: [:web_page])) end)
      assert WAVersion.status().failures == 0
    end

    test "emits telemetry with the status", %{bypass: bypass} do
      ref = :telemetry_test.attach_event_handlers(self(), [[:whatsmeow, :wa_version, :refresh]])
      on_exit(fn -> :telemetry.detach(ref) end)
      respond(bypass, "/", 200, ~s|"client_revision":2000000001,|)

      capture_log(fn -> WAVersion.refresh(opts(bypass, sources: [:web_page])) end)

      assert_received {[:whatsmeow, :wa_version, :refresh], ^ref, %{failures: 0},
                       %{
                         result: :ok,
                         source: :web_page,
                         status: %{version: {2, 3000, 2_000_000_001}}
                       }}
    end
  end

  describe "ensure_fresh/1" do
    setup do: %{bypass: Bypass.open()}

    test "refreshes a pin never refreshed", %{bypass: bypass} do
      respond(bypass, "/", 200, ~s|"client_revision":2000000002,|)

      capture_log(fn ->
        assert {:ok, {2, 3000, 2_000_000_002}} =
                 WAVersion.ensure_fresh(opts(bypass, sources: [:web_page]))
      end)
    end

    test "leaves a fresh pin alone", %{bypass: bypass} do
      respond(bypass, "/", 200, ~s|"client_revision":2000000003,|)
      capture_log(fn -> WAVersion.ensure_fresh(opts(bypass, sources: [:web_page])) end)

      # No second request: Bypass would fail the test on an unexpected one.
      assert {:ok, {2, 3000, 2_000_000_003}} =
               WAVersion.ensure_fresh(opts(bypass, sources: [:web_page], max_age_ms: 60_000))
    end

    test "is bounded by its budget" do
      # A socket that accepts and never answers.
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
      {:ok, port} = :inet.port(listen)
      on_exit(fn -> :gen_tcp.close(listen) end)

      capture_log(fn ->
        assert {:error, :timeout} =
                 WAVersion.ensure_fresh(
                   urls: %{web_page: "http://127.0.0.1:#{port}/"},
                   sources: [:web_page],
                   timeout: 5_000,
                   budget_ms: 100
                 )
      end)

      assert WAVersion.cached() == WAVersion.default_version()
    end
  end
end
