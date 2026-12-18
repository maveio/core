defmodule MaveCore.Metrics.UserAgent do
  @moduledoc """
  Browser, operating system and device fields for analytics events.

  Parsing a user agent string takes tens of milliseconds, while event traffic
  repeats a small set of strings. Parsed fields are kept in a bounded ETS table
  owned by this process, so each distinct user agent is parsed once until the
  table fills up and is cleared. Without a running cache (for example on FLAME
  workers), every call parses the string directly.
  """

  use GenServer

  @table __MODULE__
  @default_max_entries 10_000
  # Longer strings are rare and are parsed without being cached, which bounds
  # the memory the table can hold.
  @max_cached_bytes 1024

  @type fields :: %{
          browser: String.t(),
          browser_version: String.t(),
          os: String.t(),
          os_version: String.t(),
          device: String.t(),
          device_brand: String.t()
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Returns the analytics fields for a user agent string."
  @spec fields(String.t() | nil) :: fields()
  def fields(user_agent) when is_binary(user_agent) do
    case lookup(user_agent) do
      {:ok, fields} ->
        fields

      :miss ->
        fields = parse(user_agent)
        store(user_agent, fields)
        fields
    end
  end

  def fields(_user_agent), do: fields("")

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end

  defp lookup(user_agent) do
    case :ets.lookup(@table, user_agent) do
      [{_user_agent, fields}] -> {:ok, fields}
      [] -> :miss
    end
  rescue
    ArgumentError -> :miss
  end

  defp store(user_agent, _fields) when byte_size(user_agent) > @max_cached_bytes, do: :ok

  defp store(user_agent, fields) do
    if :ets.info(@table, :size) >= max_entries(), do: :ets.delete_all_objects(@table)
    :ets.insert(@table, {user_agent, fields})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp max_entries do
    :mave_core
    |> Application.get_env(:metrics_ingestion, [])
    |> Keyword.get(:user_agent_cache_size, @default_max_entries)
  end

  defp parse(user_agent) do
    parsed = UAInspector.parse(user_agent)
    client = parsed_field(parsed, :client, %{name: "Unknown", version: ""})
    os = parsed_field(parsed, :os, %{name: "Unknown", version: ""})
    device = parsed_field(parsed, :device, %{type: "desktop", brand: "", model: ""})

    %{
      browser: sanitize(client.name),
      browser_version: sanitize(client.version),
      os: sanitize(os.name),
      os_version: sanitize(os.version),
      device: sanitize(device.type, "desktop"),
      device_brand: sanitize(device.brand)
    }
  end

  defp parsed_field(parsed, field, default) when is_map(parsed) do
    case Map.get(parsed, field) do
      value when is_map(value) -> value
      _value -> default
    end
  end

  defp parsed_field(_parsed, _field, default), do: default

  defp sanitize(value, default \\ "Unknown")
  defp sanitize(:unknown, default), do: default
  defp sanitize(nil, default), do: default
  defp sanitize(value, _default) when is_binary(value), do: value
  defp sanitize(value, _default), do: to_string(value)
end
