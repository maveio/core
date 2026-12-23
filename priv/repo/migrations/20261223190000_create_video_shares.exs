defmodule MaveCore.Repo.Migrations.CreateVideoShares do
  use Ecto.Migration

  def change do
    create table(:video_shares, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :embed_id, references(:embeds, type: :binary_id, on_delete: :delete_all), null: false
      add :password_hash, :binary
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:video_shares, [:embed_id])
  end
end
