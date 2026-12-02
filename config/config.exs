import Config

config :whatsmeow_ex,
  ecto_repos: [Whatsmeow.Repo]

config :whatsmeow_ex, Whatsmeow.Repo,
  migration_primary_key: [name: :id, type: :binary_id],
  migration_foreign_key: [type: :binary_id],
  migration_timestamps: [type: :utc_datetime_usec]

config :logger,
  level: :info,
  truncate: 4096

# The metadata the library logs with; without the list Logger drops it from every line (and
# credo flags each call). Hosts set their own formatter; this governs dev and test here.
config :logger, :default_formatter,
  metadata: [
    :device_id,
    :device_jid,
    :req_id,
    :step,
    :attempt,
    :delay_ms,
    :reason,
    :code,
    :errors,
    :from,
    :node,
    :attrs,
    :children,
    :notices,
    :got,
    :uploaded,
    :initial?,
    :adv_key_bytes,
    :identity_key_bytes
  ]

import_config "#{config_env()}.exs"
