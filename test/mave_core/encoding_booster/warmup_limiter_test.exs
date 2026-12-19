defmodule MaveCore.EncodingBooster.WarmupLimiterTest do
  use ExUnit.Case, async: false

  alias MaveCore.EncodingBooster.WarmupLimiter

  setup do
    before = WarmupLimiter.in_flight(:gpu)
    on_exit(fn -> assert WarmupLimiter.in_flight(:gpu) == before end)
    {:ok, before: before}
  end

  test "grants requests up to the ceiling and tops up after a release", %{before: before} do
    ceiling = before + 5

    assert WarmupLimiter.reserve(:gpu, 3, ceiling) == 3
    assert WarmupLimiter.reserve(:gpu, 3, ceiling) == 2
    assert WarmupLimiter.reserve(:gpu, 3, ceiling) == 0
    assert WarmupLimiter.in_flight(:gpu) == before + 5

    assert :ok = WarmupLimiter.release(:gpu, 2)
    assert WarmupLimiter.reserve(:gpu, 3, ceiling) == 2

    assert :ok = WarmupLimiter.release(:gpu, 5)
  end

  test "concurrent reservations never exceed the ceiling", %{before: before} do
    ceiling = before + 12

    granted =
      1..40
      |> Task.async_stream(fn _ -> WarmupLimiter.reserve(:gpu, 3, ceiling) end,
        max_concurrency: 40
      )
      |> Enum.reduce(0, fn {:ok, count}, total -> total + count end)

    assert granted == 12
    assert WarmupLimiter.in_flight(:gpu) == before + 12
    assert :ok = WarmupLimiter.release(:gpu, granted)
  end

  test "ignores empty reservations and releases" do
    assert WarmupLimiter.reserve(:gpu, 0, 10) == 0
    assert :ok = WarmupLimiter.release(:gpu, 0)
  end
end
