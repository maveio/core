defmodule MaveCore.Metrics.UserAgentTest do
  use ExUnit.Case, async: false

  alias MaveCore.Metrics.UserAgent

  @chrome "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
  @iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 17_4 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.4 Mobile/15E148 Safari/604.1"

  setup do
    previous = Application.get_env(:mave_core, :metrics_ingestion)
    :ets.delete_all_objects(UserAgent)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:mave_core, :metrics_ingestion, previous),
        else: Application.delete_env(:mave_core, :metrics_ingestion)
    end)
  end

  test "returns the analytics fields of a user agent" do
    assert %{
             browser: "Chrome",
             browser_version: "124.0.0.0",
             os: "Windows",
             os_version: "10",
             device: "desktop"
           } = UserAgent.fields(@chrome)

    assert %{browser: "Mobile Safari", os: "iOS", device: "smartphone", device_brand: "Apple"} =
             UserAgent.fields(@iphone)
  end

  test "falls back to unknown values for missing or unrecognized user agents" do
    unknown = %{
      browser: "Unknown",
      browser_version: "",
      os: "Unknown",
      os_version: "",
      device: "desktop",
      device_brand: ""
    }

    assert UserAgent.fields(nil) == unknown
    assert UserAgent.fields("") == unknown
  end

  test "parses each distinct user agent once" do
    fields = UserAgent.fields(@chrome)

    assert [{@chrome, ^fields}] = :ets.lookup(UserAgent, @chrome)
    :ets.insert(UserAgent, {@chrome, %{fields | browser: "Cached"}})

    assert UserAgent.fields(@chrome).browser == "Cached"
  end

  test "clears the cache when it reaches its size limit" do
    Application.put_env(:mave_core, :metrics_ingestion, user_agent_cache_size: 1)

    UserAgent.fields(@chrome)
    UserAgent.fields(@iphone)

    assert :ets.info(UserAgent, :size) == 1
    assert [{@iphone, _fields}] = :ets.lookup(UserAgent, @iphone)
  end

  test "does not cache unusually long user agents" do
    long = @chrome <> String.duplicate(" x", 600)

    assert %{browser: "Chrome"} = UserAgent.fields(long)
    assert :ets.lookup(UserAgent, long) == []
  end
end
