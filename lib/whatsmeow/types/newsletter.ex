defmodule Whatsmeow.Types.Newsletter do
  @moduledoc "WhatsApp Channel (newsletter) metadata, Go `types.NewsletterMetadata` (types/newsletter.go:100)."

  alias Whatsmeow.Profile.PictureInfo
  alias Whatsmeow.Types.JID

  defmodule Text do
    @moduledoc "A channel's name or description with its edit id and time (Go `types.NewsletterText`)."
    defstruct [:text, :id, :update_time]

    @type t :: %__MODULE__{
            text: String.t() | nil,
            id: String.t() | nil,
            update_time: DateTime.t() | nil
          }
  end

  defmodule ThreadMeta do
    @moduledoc "A channel's public details (Go `types.NewsletterThreadMetadata`)."
    defstruct [
      :creation_time,
      :invite_code,
      :name,
      :description,
      :verification,
      :picture,
      :preview,
      :reaction_codes,
      subscriber_count: 0
    ]

    @type t :: %__MODULE__{
            creation_time: DateTime.t() | nil,
            invite_code: String.t() | nil,
            name: Text.t(),
            description: Text.t(),
            subscriber_count: non_neg_integer(),
            verification: :verified | :unverified | String.t() | nil,
            picture: PictureInfo.t() | nil,
            preview: PictureInfo.t() | nil,
            reaction_codes: :all | :basic | :none | :blocklist | String.t() | nil
          }
  end

  defmodule ViewerMeta do
    @moduledoc "Our own relation to a channel: muted or not, and our role (Go `types.NewsletterViewerMetadata`)."
    defstruct [:mute, :role]

    @type t :: %__MODULE__{
            mute: :on | :off | String.t() | nil,
            role: :subscriber | :guest | :admin | :owner | String.t() | nil
          }
  end

  defmodule Message do
    @moduledoc "A channel message or its counters, from a history fetch or an update (Go `types.NewsletterMessage`)."
    defstruct [
      :server_id,
      :id,
      :type,
      :timestamp,
      :reaction_counts,
      :message,
      views_count: 0,
      forwards_count: 0
    ]

    @type t :: %__MODULE__{
            server_id: integer() | nil,
            id: String.t() | nil,
            type: String.t() | nil,
            timestamp: DateTime.t() | nil,
            views_count: non_neg_integer(),
            forwards_count: non_neg_integer(),
            reaction_counts: %{String.t() => non_neg_integer()} | nil,
            message: struct() | nil
          }
  end

  defstruct [:jid, :state, :thread_meta, :viewer_meta]

  @type t :: %__MODULE__{
          jid: JID.t(),
          state: :active | :suspended | :geosuspended | String.t() | nil,
          thread_meta: ThreadMeta.t(),
          viewer_meta: ViewerMeta.t() | nil
        }
end
