defmodule MaveCore.EncodingBooster.WarmupScheduleTest do
  use ExUnit.Case, async: true

  alias MaveCore.EncodingBooster.WarmupSchedule

  @opts [warmup_lead_ms: 45_000, warmup_immediate_bytes: 100_000_000]
  @now 1_800_000_000

  test "a finished upload always warms" do
    assert WarmupSchedule.due?(:post_finish, %{}, @opts)
  end

  test "a new upload warms only when it can finish before a progress hook" do
    assert WarmupSchedule.due?(:pre_create, %{size: 0}, @opts)
    assert WarmupSchedule.due?(:pre_create, %{size: 100_000_000}, @opts)
    refute WarmupSchedule.due?(:pre_create, %{size: 100_000_001}, @opts)
    refute WarmupSchedule.due?(:pre_create, %{size: nil}, @opts)
    refute WarmupSchedule.due?(:pre_create, %{}, @opts)
  end

  test "a receiving upload warms once its average rate puts the end within the lead time" do
    progress = fn offset, elapsed ->
      %{size: 1_000_000_000, offset: offset, started_at: @now - elapsed, now: @now}
    end

    # 5 MB/s: 100 s left, then 44 s left.
    refute WarmupSchedule.due?(:post_receive, progress.(500_000_000, 100), @opts)
    assert WarmupSchedule.due?(:post_receive, progress.(780_000_000, 156), @opts)

    # A slow upload stays cold even when few bytes remain.
    refute WarmupSchedule.due?(:post_receive, progress.(950_000_000, 9_500), @opts)

    assert WarmupSchedule.due?(:post_receive, progress.(1_000_000_000, 200), @opts)
  end

  test "a receiving upload without a usable start time falls back to remaining bytes" do
    progress = %{size: 1_000_000_000, offset: 950_000_000, now: @now}

    assert WarmupSchedule.due?(:post_receive, progress, @opts)
    assert WarmupSchedule.due?(:post_receive, Map.put(progress, :started_at, @now + 30), @opts)
    refute WarmupSchedule.due?(:post_receive, %{progress | offset: 100_000_000}, @opts)
    refute WarmupSchedule.due?(:post_receive, %{size: 1_000_000_000, offset: 0}, @opts)
  end

  test "an upload with an unknown size or offset is left until it finishes" do
    refute WarmupSchedule.due?(:post_receive, %{size: nil, offset: 10}, @opts)
    refute WarmupSchedule.due?(:post_receive, %{size: 10, offset: nil}, @opts)
    refute WarmupSchedule.due?(:unknown, %{size: 10, offset: 10}, @opts)
  end

  test "invalid settings fall back to the defaults" do
    refute WarmupSchedule.due?(:pre_create, %{size: 300 * 1024 * 1024},
             warmup_immediate_bytes: -1
           )

    assert WarmupSchedule.due?(:pre_create, %{size: 200 * 1024 * 1024},
             warmup_immediate_bytes: "many"
           )
  end
end
