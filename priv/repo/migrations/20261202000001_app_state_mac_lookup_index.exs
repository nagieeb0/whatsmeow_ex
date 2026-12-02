defmodule Whatsmeow.Repo.Migrations.AppStateMacLookupIndex do
  @moduledoc """
  Index the real access path of `AppState.Store.get_mutation_mac/3`: `(jid, name, index_mac)`.
  The old `(jid, name)` index only repeated the primary-key prefix, so a REMOVE lookup scanned the
  whole collection's MACs.
  """

  use Ecto.Migration

  def change do
    create_if_not_exists(
      index(:whatsmeow_app_state_mutation_macs, [:jid, :name, :index_mac],
        name: :whatsmeow_app_state_mutation_macs_lookup_idx
      )
    )

    drop_if_exists(
      index(:whatsmeow_app_state_mutation_macs, [:jid, :name],
        name: :whatsmeow_app_state_mutation_macs_jid_name_idx
      )
    )
  end
end
