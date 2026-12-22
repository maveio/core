defmodule MaveCoreWeb.Dashboard.Flow.RunFormat do
  @moduledoc false

  use Gettext, backend: MaveCoreWeb.Gettext

  alias MaveCore.Flow.StepRegistry

  @step_names Map.new(StepRegistry.all(), &{&1["type"], &1["name"]})

  def step_name(%{step_type: "media.transcode_h264_ladder"}), do: gettext("H.264 ladder")

  def step_name(%{step_type: type} = step),
    do: Map.get(@step_names, type, Map.get(step, :step_id) || type || "—")

  def format_speed(value) when is_number(value), do: "#{Float.round(value * 1.0, 2)}×"
  def format_speed(_value), do: "-"

  def format_duration(ms) when is_integer(ms) and ms < 1000, do: "#{ms}ms"
  def format_duration(ms) when is_integer(ms), do: compact_duration(ms)
  def format_duration(_ms), do: "-"

  defp compact_duration(ms) do
    total_seconds = div(ms, 1000)
    days = div(total_seconds, 86_400)
    hours = total_seconds |> rem(86_400) |> div(3_600)
    minutes = total_seconds |> rem(3_600) |> div(60)
    seconds = rem(total_seconds, 60)

    cond do
      days > 0 -> join_duration([{days, "d"}, {hours, "h"}])
      hours > 0 -> join_duration([{hours, "h"}, {minutes, "m"}])
      minutes > 0 -> join_duration([{minutes, "m"}, {seconds, "s"}])
      true -> "#{seconds}s"
    end
  end

  defp join_duration(parts) do
    parts
    |> Enum.reject(fn {value, _unit} -> value == 0 end)
    |> Enum.map_join(" ", fn {value, unit} -> "#{value}#{unit}" end)
  end
end
