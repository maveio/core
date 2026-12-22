defmodule MaveCoreWeb.Dashboard.Flow.RunPerformance do
  @moduledoc false

  use MaveCoreWeb, :html

  import MaveCoreWeb.Dashboard.Flow.RunFormat

  alias MaveCoreWeb.DashboardComponents, as: UI

  @timings %{
    "execution" => {:avg_execution_ms, :p95_execution_ms},
    "queue" => {:avg_queue_wait_ms, :p95_queue_wait_ms},
    "dependencies" => {:avg_dependency_wait_ms, :p95_dependency_wait_ms},
    "total" => {:avg_ready_total_ms, :p95_ready_total_ms}
  }

  attr(:performance, :map, required: true)
  attr(:time_window, :any, required: true)
  attr(:filter_path, :any, required: true)

  def overview(assigns) do
    data = assigns.performance

    assigns =
      assign(assigns,
        runs: data.runs,
        peak: data.throughput |> Enum.map(& &1.total) |> Enum.max(fn -> 0 end) |> max(1),
        execution: List.first(ranking(data.step_metrics, "execution")),
        queue: List.first(ranking(data.step_metrics, "queue"))
      )

    ~H"""
    <section id="flow-performance" aria-labelledby="performance-title">
      <div class="mb-2.5 flex flex-wrap items-center justify-between gap-2">
        <div class="flex flex-col gap-0.5 @md:flex-row @md:items-center @md:gap-2.5">
          <h2 id="performance-title" class="text-sm font-medium text-stone-700">
            {gettext("Performance")}
          </h2>
          <span class="text-xs text-stone-500">{period(@performance)}</span>
        </div>
        <div class="flex items-center gap-1">
          <.open_button
            id="show-step-times"
            metric="execution"
            icon="hero-bars-3-bottom-left"
            label={gettext("Step times")}
          />
          <.open_button
            id="show-encoding-performance"
            metric="encoding"
            icon="hero-cpu-chip"
            label={gettext("Encoding")}
          />
        </div>
      </div>
      <div class="grid grid-cols-2 overflow-hidden rounded-lg border border-stone-200/80 bg-white text-xs tabular-nums text-stone-500 @4xl:grid-cols-[1.4fr_0.85fr_1fr_1fr]">
        <div class="flex min-w-0 items-center justify-between gap-3 px-3 py-3 @md:px-4">
          <div class="shrink-0">
            <div>{gettext("Runs")}</div>
            <div class="my-1 text-xl leading-6 font-medium text-stone-800">{@runs.total}</div>
            <div
              class={[@runs.failed > 0 && "text-red-600"]}
              title={gettext("Includes failures resolved later")}
            >
              {gettext("%{count} failed", count: @runs.failed)}
            </div>
          </div>
          <div
            role="group"
            aria-label={gettext("Runs per hour, UTC")}
            class="flex h-12 min-w-0 max-w-56 flex-1 items-end"
          >
            <.bar
              :for={item <- @performance.throughput}
              item={item}
              peak={@peak}
              since={@performance.since}
              selected={@time_window}
              filter_path={@filter_path}
            />
          </div>
        </div>
        <div
          id="run-duration-summary"
          class="border-l border-stone-100 px-3 py-3 @md:px-4"
          title={gettext("From start to finish for %{count} completed runs", count: @runs.completed)}
        >
          <div>{gettext("Avg run time")}</div>
          <div class="my-1 text-xl leading-6 font-medium text-stone-800">
            {duration(@runs.avg_duration_ms)}
          </div>
          <div title={percentile_label()}>{gettext("P95")} {duration(@runs.p95_duration_ms)}</div>
        </div>
        <.slowest
          id="slowest-step"
          label={gettext("Slowest step")}
          metric="execution"
          row={@execution}
        />
        <.slowest id="longest-queue" label={gettext("Longest queue")} metric="queue" row={@queue} />
      </div>
    </section>
    """
  end

  defp open_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="show_performance"
      phx-value-metric={@metric}
      class="inline-flex cursor-pointer items-center gap-1 rounded-md bg-stone-100 px-2 py-1.5 text-xs font-medium text-stone-600 hover:bg-stone-200 hover:text-stone-800 @md:gap-1.5 @md:px-2.5"
    >
      <UI.icon name={@icon} class="size-3.5 text-stone-500" />
      {@label}
    </button>
    """
  end

  defp bar(assigns) do
    item = assigns.item
    from = if DateTime.before?(item.bucket, assigns.since), do: assigns.since, else: item.bucket
    window = {from, DateTime.add(item.bucket, 1, :hour)}

    selected = selected_bucket?(assigns.selected, item.bucket)

    title =
      gettext("%{hour} UTC · %{runs} · %{failed} failed",
        hour: Calendar.strftime(from, "%d %b %H:%M"),
        runs: ngettext("1 run", "%{count} runs", item.total),
        failed: item.failed
      )

    assigns = assign(assigns, window: window, active: selected, title: title)

    ~H"""
    <span :if={@item.total == 0 && !@active} title={@title} class="min-w-0 flex-1 px-px">
      <span class="block h-0.5 rounded-sm bg-stone-200"></span>
    </span>
    <.link
      :if={@item.total > 0 || @active}
      id={"throughput-bucket-#{DateTime.to_unix(@item.bucket)}"}
      patch={@filter_path.(if(@active, do: nil, else: @window))}
      title={@title}
      aria-label={@title}
      aria-current={@active && "true"}
      class="group flex h-full min-w-0 flex-1 items-end px-px focus-visible:outline-blue-500"
    >
      <span
        class={[
          "flex w-full min-w-px flex-col justify-end overflow-hidden rounded-sm group-hover:bg-blue-500",
          @active && "bg-blue-600",
          !@active && "bg-blue-300"
        ]}
        style={"height: #{bar_height(@item.total, @peak)}%"}
      >
        <span
          :if={@item.failed > 0}
          class="block min-h-0.5 w-full bg-red-400"
          style={"height: #{round(100 * @item.failed / @item.total)}%"}
        ></span>
      </span>
    </.link>
    """
  end

  defp selected_bucket?({%DateTime{} = from, %DateTime{} = to}, bucket) do
    DateTime.compare(from, bucket) != :lt and
      DateTime.compare(to, DateTime.add(bucket, 1, :hour)) == :eq
  end

  defp selected_bucket?(_, _), do: false

  defp bar_height(0, _), do: 5
  defp bar_height(count, peak), do: max(round(100 * count / peak), 10)

  defp slowest(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      phx-click="show_performance"
      phx-value-metric={@metric}
      class="group min-w-0 cursor-pointer border-t border-stone-100 px-3 py-3 text-left even:border-l hover:bg-stone-50 @md:px-4 @4xl:border-t-0 @4xl:border-l"
    >
      <span class="flex items-center gap-1.5">
        {@label}
        <span class="text-[0.65rem] text-stone-400" title={percentile_label()}>P95</span>
      </span>
      <span class="my-1 block text-xl leading-6 font-medium text-stone-800">{duration(
        @row && @row.p95
      )}</span>
      <span class="block truncate group-hover:text-blue-600" title={@row && @row.step_type}>
        {if @row, do: step_name(@row), else: gettext("No samples")}
      </span>
    </button>
    """
  end

  defp duration(nil), do: "—"
  defp duration(ms), do: format_duration(ms)

  defp period(performance),
    do: gettext("Last %{hours}h · all runs", hours: performance.since_hours)

  defp percentile_label, do: gettext("95th percentile of measured durations")

  defp ranking(metrics, metric) do
    {avg, p95} = Map.fetch!(@timings, metric)

    metrics
    |> Enum.filter(&is_integer(&1[p95]))
    |> Enum.map(&%{step_type: &1.step_type, count: &1.count, avg: &1[avg], p95: &1[p95]})
    |> Enum.sort_by(&{-&1.p95, &1.step_type})
  end

  attr(:performance, :map, required: true)
  attr(:metric, :string, required: true)
  attr(:encoding, :map, default: nil)
  attr(:step_type, :string, default: nil)
  attr(:filter_path, :any, required: true)

  def panel(assigns) do
    ~H"""
    <UI.modal
      id="flow-performance-panel"
      show={true}
      title={gettext("Performance")}
      compact={true}
      interactive_background={true}
      panel_class="relative w-full sm:max-w-[37rem]"
      on_cancel={JS.push("close_performance")}
    >
      <button
        id="close-performance"
        phx-mounted={JS.push_focus() |> JS.focus()}
        phx-remove={JS.pop_focus()}
        type="button"
        phx-click="close_performance"
        aria-label={gettext("Close performance")}
        class="absolute right-4 top-3.5 flex size-9 cursor-pointer items-center justify-center rounded-md text-stone-500 hover:bg-stone-200"
      >
        <UI.icon name="hero-x-mark" class="size-5" />
      </button>
      <aside
        class="flex h-full flex-col text-xs text-stone-600"
        aria-label={gettext("Performance breakdown")}
      >
        <div class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-b border-stone-200 py-3.5">
          <div class="flex gap-1">
            <.tab
              id="performance-steps"
              metric="execution"
              active={@metric != "encoding"}
              label={gettext("Step times")}
            />
            <.tab
              id="performance-encoding"
              metric="encoding"
              active={@metric == "encoding"}
              label={gettext("Encoding")}
            />
          </div>
          <div class="text-stone-500">{period(@performance)}</div>
        </div>
        <%= if @metric == "encoding" do %>
          <.encoding encoding={@encoding} />
        <% else %>
          <.steps
            metrics={@performance.step_metrics}
            metric={@metric}
            step_type={@step_type}
            filter_path={@filter_path}
          />
        <% end %>
      </aside>
    </UI.modal>
    """
  end

  defp tab(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="show_performance"
      phx-value-metric={@metric}
      aria-pressed={to_string(@active)}
      class={[
        "cursor-pointer rounded-md px-3 py-2 font-medium",
        @active && "bg-stone-100 text-stone-800",
        !@active && "text-stone-500 hover:bg-stone-50"
      ]}
    >
      {@label}
    </button>
    """
  end

  defp steps(assigns) do
    rows = ranking(assigns.metrics, assigns.metric)

    peak =
      case rows do
        [] -> 1
        [row | _] -> max(row.p95, 1)
      end

    assigns = assign(assigns, rows: rows, peak: peak)

    ~H"""
    <div class="flex min-h-0 flex-1 flex-col">
      <div class="flex flex-wrap gap-0.5 pt-4" role="group" aria-label={gettext("Rank steps by")}>
        <.tab
          :for={
            {metric, label} <- [
              {"execution", gettext("Processing")},
              {"queue", gettext("Queue")},
              {"dependencies", gettext("Dependencies")},
              {"total", gettext("Total")}
            ]
          }
          id={"metric-#{metric}"}
          metric={metric}
          active={@metric == metric}
          label={label}
        />
      </div>
      <p class="py-2.5 text-stone-500">{metric_description(@metric)}</p>
      <div class={[
        "border-b border-stone-200 py-2 text-[0.68rem] font-medium text-stone-500",
        row_layout()
      ]}>
        <span class="text-left">{gettext("Step")}</span>
        <span>{gettext("Count")}</span>
        <span>{gettext("Avg")}</span>
        <span class="text-stone-700" title={percentile_label()}>P95 ↓</span>
      </div>
      <div
        id="step-ranking"
        class="min-h-0 flex-1 divide-y divide-stone-100 overflow-y-auto overscroll-contain pb-6"
      >
        <.link
          :for={row <- @rows}
          id={"inspect-step-#{step_type_dom_id(row.step_type)}"}
          patch={@filter_path.(row.step_type)}
          title={gettext("Filter run history by %{step}", step: row.step_type)}
          aria-current={row.step_type == @step_type && "true"}
          class={[
            "group py-3 hover:bg-stone-50",
            row_layout(),
            row.step_type == @step_type && "bg-blue-50"
          ]}
        >
          <div class="min-w-0 text-left">
            <span class="flex items-center gap-1 font-medium text-stone-700 group-hover:text-blue-600">
              <span class="truncate">{step_name(row)}</span>
              <UI.icon
                name="hero-arrow-up-right"
                class="size-3 shrink-0 text-stone-400 group-hover:text-blue-600"
              />
            </span>
            <div class="mt-1.5 h-1 overflow-hidden rounded-full bg-stone-100">
              <div
                :if={row.p95 > 0}
                style={"width: #{Float.round(100 * row.p95 / @peak, 2)}%"}
                class={["h-full min-w-0.5 rounded-full", bar_color(@metric)]}
              >
              </div>
            </div>
          </div>
          <span class="text-stone-500">{row.count}</span>
          <span>{duration(row.avg)}</span>
          <span class="font-medium text-stone-800">{duration(row.p95)}</span>
        </.link>
        <div :if={@rows == []} class="py-8 text-center text-stone-500">
          {gettext("No completed steps")}
        </div>
      </div>
    </div>
    """
  end

  defp row_layout,
    do:
      "grid grid-cols-[minmax(0,1fr)_2.75rem_4rem_4rem] items-center gap-1.5 text-right tabular-nums sm:grid-cols-[minmax(0,1fr)_3.5rem_5.25rem_5.25rem] sm:gap-3"

  defp bar_color("queue"), do: "bg-amber-400"
  defp bar_color("dependencies"), do: "bg-stone-400"
  defp bar_color(_), do: "bg-blue-400"

  defp metric_description("execution"), do: gettext("Time spent doing the work.")
  defp metric_description("queue"), do: gettext("Time from scheduling to starting work.")

  defp metric_description("dependencies"),
    do: gettext("Time waiting for earlier steps before scheduling.")

  defp metric_description("total"),
    do: gettext("Time from step creation to completion, including waits.")

  defp encoding(assigns) do
    {media, other} = Enum.split_with(assigns.encoding.metrics, &encode?/1)
    assigns = assign(assigns, media: media, other: other)

    ~H"""
    <section
      id="encoding-performance"
      class="@container min-h-0 flex-1 overflow-y-auto overscroll-contain pb-6"
    >
      <div :for={section <- @encoding.sections}>{section}</div>
      <.workloads :if={@media != []} label={gettext("FFmpeg encodes")} rows={@media} />
      <div :if={@media == [] && @encoding.sections == []} class="py-8 text-center text-stone-500">
        {gettext("No completed encodes")}
      </div>
      <details
        :if={@other != []}
        id="other-ffmpeg-steps"
        phx-mounted={JS.ignore_attributes("open")}
        class="mt-5 border-t border-stone-200"
      >
        <summary class="cursor-pointer py-3 font-medium text-stone-600 hover:text-stone-800">
          {gettext("Other FFmpeg steps (%{count})", count: length(@other))}
        </summary>
        <.workloads rows={@other} label={nil} />
      </details>
    </section>
    """
  end

  defp workloads(assigns) do
    ~H"""
    <div class={[@label && "mt-5"]}>
      <h3 :if={@label} class="text-sm font-medium text-stone-700">{@label}</h3>
      <div class="mt-2 divide-y divide-stone-100 border-t border-stone-100">
        <div :for={row <- @rows} class="py-3">
          <div class="flex flex-wrap items-baseline justify-between gap-1">
            <span class="font-medium text-stone-700">{step_name(row)}</span>
            <span class="text-stone-500">{ngettext("1 sample", "%{count} samples", row.count)}</span>
          </div>
          <div class="mt-1 wrap-anywhere text-stone-500">
            {encoding_executor_label(row.executor)} · {row.hardware_profile ||
              gettext("Hardware not reported")}
            <span :if={ffmpeg_workload_label(row) != ""}> · {ffmpeg_workload_label(row)}</span>
          </div>
          <dl class="mt-2.5 grid grid-cols-2 gap-2 tabular-nums @sm:grid-cols-4">
            <.measure
              label={gettext("Median speed")}
              value={format_speed(row.p50_speed_x)}
              title={gettext("%{count} speed samples", count: row.speed_samples)}
            />
            <.measure label={gettext("Median FFmpeg")} value={duration(row.p50_ffmpeg_elapsed_ms)} />
            <.measure label={gettext("Median step")} value={duration(row.p50_step_elapsed_ms)} />
            <.measure label={gettext("P95 step")} value={duration(row.p95_step_elapsed_ms)} />
          </dl>
        </div>
      </div>
    </div>
    """
  end

  defp measure(assigns) do
    ~H"""
    <div title={assigns[:title]}>
      <dt class="text-[0.68rem] text-stone-500">{@label}</dt>
      <dd class="mt-0.5 font-medium text-stone-800">{@value}</dd>
    </div>
    """
  end

  defp encode?(%{step_type: "media.transcode_" <> _}), do: true
  defp encode?(%{step_type: "media.package_" <> _}), do: false
  defp encode?(row), do: present_metric_part(row.codec) != nil

  defp encoding_executor_label("encoding_booster"), do: gettext("CPU booster")
  defp encoding_executor_label("gpu_encoding_booster"), do: gettext("GPU booster")
  defp encoding_executor_label("flame"), do: "FLAME"
  defp encoding_executor_label("inline"), do: gettext("App worker")
  defp encoding_executor_label(_executor), do: gettext("Unknown executor")

  defp ffmpeg_workload_label(metric) do
    [
      present_metric_part(metric.codec),
      ffmpeg_output_profile(metric),
      preset_label(metric.preset)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" / ")
  end

  defp ffmpeg_output_profile(%{variants: variants})
       when is_binary(variants) and variants != "-" do
    case Jason.decode(variants) do
      {:ok, values} when is_list(values) -> Enum.join(values, ", ")
      _other -> variants
    end
  end

  defp ffmpeg_output_profile(%{size: size}), do: present_metric_part(size)

  defp preset_label(preset) when is_binary(preset) and preset not in ["", "-", "nil"],
    do: "preset #{preset}"

  defp preset_label(_preset), do: nil

  defp present_metric_part(value) when is_binary(value) and value not in ["", "-", "nil"],
    do: value

  defp present_metric_part(_value), do: nil

  defp step_type_dom_id(step_type) when is_binary(step_type) do
    step_type
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/, "-")
    |> String.trim("-")
  end

  defp step_type_dom_id(_step_type), do: "unknown"
end
