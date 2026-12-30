defmodule MaveCore.Repo.Migrations.CreateVideoImports do
  use Ecto.Migration

  def change do
    create table(:video_imports, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :space_id, references(:spaces, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, references(:users, type: :binary_id, on_delete: :nilify_all)
      add :provider, :string, null: false
      add :status, :string, null: false
      add :reason, :string
      add :account_id, :string, null: false
      add :account_name, :string
      add :access_token, :binary
      add :folders, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    create index(:video_imports, [:space_id, :inserted_at])

    # A space runs one import at a time.
    create unique_index(:video_imports, [:space_id],
             where: "status in ('scanning', 'ready', 'running', 'paused')",
             name: :video_imports_active_space_index
           )

    create table(:video_import_items, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :video_import_id,
          references(:video_imports, type: :binary_id, on_delete: :delete_all),
          null: false

      add :embed_id, references(:embeds, type: :binary_id, on_delete: :nilify_all)
      add :external_id, :string, null: false
      add :external_url, :text
      add :external_embed_url, :text
      add :folder_id, :string
      add :title, :text
      add :position, :integer, null: false
      add :status, :string, null: false
      add :reason, :string
      add :domain_restricted, :boolean, null: false, default: false
      add :subtitles, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:video_import_items, [:video_import_id, :external_id])
    create index(:video_import_items, [:video_import_id, :status, :position])
    create index(:video_import_items, [:embed_id])
  end
end
