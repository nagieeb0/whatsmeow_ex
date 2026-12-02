defmodule Whatsmeow.AppState.EventsToEmitTest do
  # The background sync crashed on `not nil` here with the setting unset, after storing the patches,
  # so no mutation event or SyncComplete was ever sent.
  use ExUnit.Case, async: false

  alias Whatsmeow.AppState

  test "unset setting: a full sync emits nothing, an incremental one everything" do
    Application.delete_env(:whatsmeow_ex, :app_state_events_on_full_sync)
    assert AppState.events_to_emit(true, [:a, :b]) == []
    assert AppState.events_to_emit(false, [:a, :b]) == [:a, :b]
  end

  test "opting in emits on a full sync too" do
    Application.put_env(:whatsmeow_ex, :app_state_events_on_full_sync, true)
    on_exit(fn -> Application.delete_env(:whatsmeow_ex, :app_state_events_on_full_sync) end)
    assert AppState.events_to_emit(true, [:a]) == [:a]
  end
end
