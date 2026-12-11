defmodule Whatsmeow.Retry.RecentCacheTest do
  use ExUnit.Case, async: false

  alias Whatsmeow.Retry.RecentCache

  setup do
    RecentCache.clear()
    :ok
  end

  test "put/get round-trips an entry" do
    :ok = RecentCache.put("1@s.whatsapp.net", "MSG1", "hello", "text")

    assert {:ok, entry} = RecentCache.get("1@s.whatsapp.net", "MSG1")
    assert entry.to_jid == "1@s.whatsapp.net"
    assert entry.message_id == "MSG1"
    assert entry.plaintext == "hello"
    assert entry.msg_type == "text"
    assert is_integer(entry.stored_at)
  end

  test "get/2 returns :not_found for unknown keys" do
    assert RecentCache.get("999@s.whatsapp.net", "MISSING") == :not_found
  end

  test "put/4 is idempotent on the same key (no LRU bump)" do
    :ok = RecentCache.put("1@x", "ID", "v1", "text")
    :ok = RecentCache.put("1@x", "ID", "v2", "text")

    assert {:ok, entry} = RecentCache.get("1@x", "ID")
    assert entry.plaintext == "v2"
    assert RecentCache.size() == 1
  end

  test "exceeding capacity evicts the oldest" do
    # We can't reconfigure the running cache mid-test cheaply; rely on the
    # default 256-entry capacity.
    capacity = RecentCache.capacity()

    # Insert capacity+5 distinct entries; assert size never exceeds capacity.
    for i <- 1..(capacity + 5) do
      :ok = RecentCache.put("user#{i}@x", "ID#{i}", "plain#{i}", "text")
    end

    assert RecentCache.size() <= capacity

    # The oldest entry (the very first) should have been evicted.
    assert RecentCache.get("user1@x", "ID1") == :not_found

    # The newest entry must still be there.
    last = capacity + 5
    assert {:ok, _} = RecentCache.get("user#{last}@x", "ID#{last}")
  end

  # 2026-12-10: three messages sent at 14:00 were retried by the phone at 14:04:58, 54 s after the
  # bridge restarted, and logged "retry receipt for an unknown or expired message": never readable.
  @tag :tmp_dir
  test "a sent message is still answerable after the cache restarts", %{tmp_dir: dir} do
    Application.put_env(:whatsmeow_ex, :store_dir, dir)
    on_exit(fn -> Application.delete_env(:whatsmeow_ex, :store_dir) && restart_cache() end)

    restart_cache()
    :ok = RecentCache.put("205084872937527@lid", "3EB03830FA26E7429D991C", "plan", "text")

    restart_cache()
    assert {:ok, %{plaintext: "plan"}} = RecentCache.get_by_id("3EB03830FA26E7429D991C")
    # Still the oldest after the restart: the first to go once the cache is full again.
    for i <- 1..RecentCache.capacity(), do: :ok = RecentCache.put("x@lid", "NEW#{i}", "p", "text")
    assert :not_found = RecentCache.get_by_id("3EB03830FA26E7429D991C")
    assert {:ok, _} = RecentCache.get_by_id("NEW1")
  end

  # The supervisor restarts the cache, as a bridge restart starts it afresh.
  defp restart_cache do
    old = Process.whereis(RecentCache)
    :ok = GenServer.stop(RecentCache)
    wait_restarted(old)
  end

  defp wait_restarted(old) do
    case Process.whereis(RecentCache) do
      # The name is registered before `init/1` runs; `:sys.get_state/1` waits for it to finish.
      pid when is_pid(pid) and pid != old -> :sys.get_state(pid) && :ok
      _ -> Process.sleep(5) && wait_restarted(old)
    end
  end

  test "clear/0 wipes everything" do
    :ok = RecentCache.put("a@x", "1", "p", "text")
    :ok = RecentCache.put("b@x", "2", "p", "text")

    :ok = RecentCache.clear()

    assert RecentCache.size() == 0
    assert RecentCache.get("a@x", "1") == :not_found
  end
end
