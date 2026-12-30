defmodule MaveCore.VideoImports.Import do
  @moduledoc false
  use MaveCore.Schema

  alias MaveCore.Accounts.User
  alias MaveCore.Spaces.Space
  alias MaveCore.VideoImports.Item

  @active_statuses [:scanning, :ready, :running, :paused]

  schema "video_imports" do
    field :provider, Ecto.Enum, values: [:vimeo]
    field :status, Ecto.Enum, values: @active_statuses ++ [:completed, :failed, :cancelled]
    # Why an import is paused or has failed.
    field :reason, :string
    field :account_id, :string
    field :account_name, :string
    # Encrypted, and removed as soon as the import no longer needs it.
    field :access_token, :binary, redact: true
    # Provider folder ID => %{"name", "parent_id", "embed_id"}
    field :folders, :map, default: %{}

    belongs_to :space, Space
    belongs_to :user, User
    has_many :items, Item, foreign_key: :video_import_id

    timestamps()
  end

  def active_statuses, do: @active_statuses
end
