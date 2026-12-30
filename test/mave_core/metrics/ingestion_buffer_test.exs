defmodule MaveCore.Metrics.IngestionBufferTest do
  use MaveCore.DataCase, async: false

  import Ecto.Query

  alias Broadway.{Message, NoopAcknowledger}
  alias MaveCore.Accounts
  alias MaveCore.ClickHouseRepo
  alias MaveCore.Embeds
  alias MaveCore.Metrics.{Event, IngestionBuffer}

  @session_id "12090000-0000-4000-8000-000000000001"

  setup do
    previous = Application.get_env(:mave_core, :shared_storage_space_hash)
    Application.put_env(:mave_core, :shared_storage_space_hash, "share")

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mave_core, :shared_storage_space_hash),
        else: Application.put_env(:mave_core, :shared_storage_space_hash, previous)
    end)

    {:ok, user} =
      Accounts.create_user("ingestion-#{System.unique_integer([:positive])}@example.com")

    space = user.current_space_membership.space
    {:ok, embed} = Embeds.create_video_embed(space)
    %{space: space, embed: embed}
  end

  test "counts a view under an old shared ID for the video's current space", %{
    space: space,
    embed: embed
  } do
    ingest(["share" <> embed.hash, space.hash <> embed.hash])

    assert stored(embed.hash) == [space.hash, space.hash]
  end

  test "keeps the ID of other spaces, deleted videos and unknown videos", %{embed: embed} do
    ingest(["other" <> embed.hash])
    assert stored(embed.hash) == ["other"]

    {:ok, _deleted} = Embeds.delete_embed(embed)
    ingest(["share" <> embed.hash])
    assert stored(embed.hash) == ["other", "share"]

    unknown = "x" <> String.slice(embed.hash, 1, 9)
    ingest(["share" <> unknown])
    assert stored(unknown) == ["share"]
  end

  test "does not look anything up without a shared storage space", %{embed: embed} do
    Application.delete_env(:mave_core, :shared_storage_space_hash)

    ingest(["share" <> embed.hash])

    assert stored(embed.hash) == ["share"]
  end

  defp ingest(embed_ids) do
    messages =
      Enum.map(embed_ids, fn embed_id ->
        event = %{"name" => "play", "session_id" => @session_id, "embed_id" => embed_id}
        message = %Message{data: event, acknowledger: {NoopAcknowledger, nil, nil}}
        IngestionBuffer.handle_message(:default, message, %{})
      end)

    results = IngestionBuffer.handle_batch(:clickhouse, messages, %{}, %{})
    assert Enum.all?(results, &(&1.status == :ok))
  end

  defp stored(embed_hash) do
    database = ClickHouseRepo.config()[:database]

    from(event in {"events", Event},
      where: event.embed_hash == ^embed_hash,
      order_by: event.space_hash,
      select: event.space_hash
    )
    |> ClickHouseRepo.all(prefix: database)
  end
end
