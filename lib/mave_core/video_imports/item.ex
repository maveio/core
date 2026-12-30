defmodule MaveCore.VideoImports.Item do
  @moduledoc false
  use MaveCore.Schema

  alias MaveCore.Embeds.Embed
  alias MaveCore.VideoImports.Import

  schema "video_import_items" do
    field :external_id, :string
    field :external_url, :string
    field :external_embed_url, :string
    field :folder_id, :string
    field :title, :string
    field :position, :integer
    field :status, Ecto.Enum, values: [:pending, :processing, :completed, :skipped, :failed]
    field :reason, :string
    # The provider only allowed this video on selected websites.
    field :domain_restricted, :boolean, default: false
    # Language => WebVTT, kept until the imported video can store it.
    field :subtitles, :map, default: %{}

    belongs_to :video_import, Import
    belongs_to :embed, Embed

    timestamps()
  end
end
