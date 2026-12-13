defmodule MaveCore.Assets.Subtitle do
  @moduledoc false
  use MaveCore.Schema
  import Ecto.Changeset

  alias MaveCore.Assets.Video

  schema "subtitles" do
    field :path, :string
    field :language, :string
    field :sdh, :boolean, default: false

    belongs_to :video, Video

    timestamps()
  end

  def label(subtitle) do
    name =
      MaveCore.Languages.spoken_language(subtitle.language) ||
        String.upcase(subtitle.language || "und")

    if subtitle.sdh, do: name <> " (SDH)", else: name
  end

  def track_key(language, %{sdh: true}), do: language <> "_sdh"
  def track_key(language, _), do: language

  def changeset(subtitle, attrs) do
    subtitle
    |> cast(attrs, [:video_id, :language, :path, :sdh])
    |> validate_required([:video_id])
    |> foreign_key_constraint(:video_id)
  end
end
