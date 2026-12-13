defmodule MaveCore.Repo.Migrations.AddSdhToSubtitles do
  use Ecto.Migration

  def change do
    alter table(:subtitles) do
      add :sdh, :boolean, null: false, default: false
    end
  end
end
