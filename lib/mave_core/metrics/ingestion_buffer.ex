defmodule MaveCore.Metrics.IngestionBuffer do
  @moduledoc false

  use Broadway

  alias Broadway.Message
  alias MaveCore.ClickHouseRepo
  alias MaveCore.EmbedId
  alias MaveCore.Embeds
  alias MaveCore.Metrics.UserAgent
  alias MaveCore.SharedStorageSpace

  require Logger

  def start_link(_opts) do
    batch_timeout =
      :mave_core
      |> Application.get_env(:metrics_ingestion, [])
      |> Keyword.get(:clickhouse_batch_timeout, 1000)

    Broadway.start_link(__MODULE__,
      name: __MODULE__,
      producer: [
        module: {Broadway.DummyProducer, []}
      ],
      processors: [
        default: [concurrency: 5]
      ],
      batchers: [
        clickhouse: [
          batch_size: 1000,
          batch_timeout: batch_timeout,
          concurrency: 2
        ]
      ]
    )
  end

  def push(events) when is_list(events) do
    messages =
      Enum.map(events, fn event ->
        %Message{
          data: event,
          acknowledger: {Broadway.NoopAcknowledger, nil, nil}
        }
      end)

    Broadway.push_messages(__MODULE__, messages)
  end

  def push(event), do: push([event])

  @impl true
  def handle_message(_, message, _) do
    # Rows are formatted here, in the concurrent processors, so user agent
    # parsing does not serialize behind the ClickHouse batchers.
    message
    |> Message.update_data(&format_row/1)
    |> Message.put_batcher(:clickhouse)
  end

  @impl true
  def handle_batch(:clickhouse, messages, _batch_info, _context) do
    formatted_rows = messages |> Enum.map(& &1.data) |> follow_moved_videos()

    # We use schema-less insert_all.
    # Must use the dynamic database name.
    config = MaveCore.ClickHouseRepo.config()
    db_name = config[:database] || "mave_metrics"
    # insert_all allows {prefix, table} tuple?
    # Or strict table name string?
    # Ecto supports passing a schema module OR a table name.
    # To support dynamic database (prefix), we typically use schema with @schema_prefix or options [prefix: ...].
    # But insert_all accepts `prefix` option.

    try do
      {_count, _} =
        ClickHouseRepo.insert_all(MaveCore.Metrics.Event, formatted_rows, prefix: db_name)

      # If successful, return messages
      messages
    rescue
      e ->
        Logger.error("Failed to insert metrics batch: #{inspect(e)}")
        Enum.map(messages, &Message.failed(&1, e))
    end
  end

  # A page can still use the ID a video had in the shared storage space after its
  # space moved to storage of its own. Its events belong to the current space.
  defp follow_moved_videos(rows) do
    embed_hashes =
      for row <- rows, SharedStorageSpace.hash?(row.space_hash), uniq: true, do: row.embed_hash

    current = Embeds.current_space_hashes(embed_hashes)

    Enum.map(rows, fn row ->
      if SharedStorageSpace.hash?(row.space_hash),
        do: %{row | space_hash: Map.get(current, row.embed_hash, row.space_hash)},
        else: row
    end)
  rescue
    error ->
      # Keep the events under the ID they were sent with.
      Logger.error("Failed to look up moved videos for metrics: #{inspect(error)}")
      rows
  end

  defp format_row(row) do
    %{space_hash: space_hash, embed_hash: embed_hash} = split_embed_id(row["embed_id"])
    timestamp = row["timestamp"] || System.system_time(:millisecond)

    Map.merge(UserAgent.fields(row["user_agent"]), %{
      timestamp: DateTime.from_unix!(timestamp * 1000, :microsecond),
      name: row["name"],
      session_id: row["session_id"],
      space_hash: space_hash,
      embed_hash: embed_hash,
      video_time: (row["video_time"] || 0.0) * 1.0,
      duration: (row["duration"] || 0.0) * 1.0,
      source_url: row["source_url"] || "",
      component: row["component"] || ""
    })
  end

  defp split_embed_id(embed_id) when is_binary(embed_id) do
    case EmbedId.split(embed_id) do
      {:ok, parts} -> parts
      :error -> %{space_hash: "", embed_hash: ""}
    end
  end

  defp split_embed_id(_embed_id), do: %{space_hash: "", embed_hash: ""}
end
