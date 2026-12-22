defmodule MaveCoreWeb.Dashboard.Flow.Runs do
  @moduledoc false

  use MaveCoreWeb, :live_view

  import MaveCoreWeb.DashboardComponents
  import MaveCoreWeb.Dashboard.Flow.RunFormat

  alias MaveCore.Flow.Admin
  alias MaveCore.Flow.Diagnostics
  alias MaveCore.Flow.Events, as: FlowEvents
  alias MaveCore.Flow.Resolution
  alias MaveCoreWeb.Dashboard.Flow.{RunPerformance, RunTiming}
  alias MaveCoreWeb.DashboardRoutes
  alias Phoenix.LiveView.JS

  @per_page 25
  @step_preview_limit 5
  @issues ~w(blocked stalled warnings)
  @statuses ~w(all queued running succeeded failed resolved cancelled) ++ @issues

  def mount(_params, _session, socket) do
    {execution_sections, sections} =
      :mave_core
      |> Application.get_env(:extra_flow_run_sections, [])
      |> Enum.split_with(fn %{module: module} ->
        Code.ensure_loaded?(module) and function_exported?(module, :executions, 1)
      end)

    {:ok,
     socket
     |> assign(:page_title, gettext("Runs"))
     |> assign(:operations_enabled, Admin.dashboard_enabled_for?(socket.assigns.current_user))
     |> assign(:operations, nil)
     |> assign(:breakdown, nil)
     |> assign(:encoding, nil)
     |> assign(:error_details, nil)
     |> assign(:retrying, nil)
     |> assign(:recovering, nil)
     |> assign(:page, 1)
     |> assign(:total_pages, 0)
     |> assign(:status, "all")
     |> assign(:video_status, "existing")
     |> assign(:step_type, nil)
     |> assign(:time_window, nil)
     |> assign(:selected_run_id, nil)
     |> assign(:all_steps, false)
     |> assign(:pending_new_runs, false)
     |> assign(:execution_sections, execution_sections)
     |> assign(:extra_run_sections, sections)
     |> maybe_subscribe_flow_events()}
  end

  def handle_params(params, _url, socket) do
    if socket.assigns.operations_enabled do
      {params, selected} = selected_run_params(params)
      status = parse_status(params["status"])

      {:noreply,
       socket
       |> assign_new(:performance, &Diagnostics.performance_overview/0)
       |> assign(:breakdown, nil)
       |> assign(:encoding, nil)
       |> assign(:selected_run_id, selected)
       |> assign(:all_steps, false)
       |> assign(:error_details, nil)
       |> assign(:status, status)
       |> assign(:video_status, video_filter(status, params["video_status"]))
       |> assign(:step_type, parse_step_type(params["step_type"]))
       |> assign(:time_window, parse_time_window(params["time_from"], params["time_to"]))
       |> load_operations(parse_page(params["page"]))}
    else
      {:noreply,
       push_navigate(socket, to: DashboardRoutes.videos_path(socket.assigns.current_space))}
    end
  end

  defp selected_run_params(%{"run" => id} = params) do
    with {:ok, id} <- MaveCore.LegacyShortUUID.cast(id),
         page when is_integer(page) <- Diagnostics.global_run_page(id, @per_page) do
      {%{"page" => to_string(page), "video_status" => "all"}, id}
    else
      _ -> {params, nil}
    end
  end

  defp selected_run_params(params), do: {params, nil}

  def handle_info(:refresh_dashboard, socket) do
    Process.send_after(self(), :refresh_dashboard, :timer.minutes(1))

    socket = assign(socket, :performance, Diagnostics.performance_overview())
    socket = if socket.assigns.breakdown == "encoding", do: load_encoding(socket), else: socket

    if socket.assigns.status in @issues && !socket.assigns.selected_run_id do
      {:noreply, load_operations(socket, socket.assigns.page)}
    else
      {:noreply, socket}
    end
  end

  def handle_info(
        {:flow_run_updated, %{"status" => state}},
        %{assigns: %{status: filter, selected_run_id: nil, operations_enabled: true}} = socket
      )
      when filter in @issues and state in ["succeeded", "failed", "cancelled"] do
    {:noreply, load_operations(socket, socket.assigns.page)}
  end

  def handle_info(
        {:flow_run_updated, %{"status" => "succeeded", "flow_run_id" => run_id} = payload},
        %{assigns: %{operations_enabled: true}} = socket
      ) do
    failures = Enum.filter(socket.assigns.operations.attention_runs, &(&1.status == "failed"))
    resolutions = Resolution.for_runs(failures)

    if Enum.any?(failures, &(Map.get(resolutions, &1.id) != &1.resolution)) do
      {:noreply, load_operations(socket, socket.assigns.page)}
    else
      {:noreply, refresh_operation_run(socket, run_id, payload)}
    end
  end

  def handle_info(
        {:flow_run_updated, %{"resolution" => _resolution}},
        %{assigns: %{operations_enabled: true}} = socket
      ) do
    {:noreply, load_operations(socket, socket.assigns.page)}
  end

  def handle_info({:flow_run_updated, %{"flow_run_id" => flow_run_id} = payload}, socket)
      when is_binary(flow_run_id) do
    {:noreply, refresh_operation_run(socket, flow_run_id, payload)}
  end

  def handle_info({:flow_run_updated, _payload}, socket) do
    {:noreply, socket}
  end

  def handle_event("filter_issue", %{"issue" => issue}, socket) when issue in ["all" | @issues] do
    a = socket.assigns
    videos = video_filter(issue, a.video_status)
    {:noreply, push_patch(socket, to: runs_path(1, issue, a.step_type, a.time_window, videos))}
  end

  def handle_event("filter_issue", _, socket), do: {:noreply, socket}

  def handle_event("previous_page", _params, socket) do
    {:noreply,
     push_patch(socket,
       to:
         runs_path(
           max(socket.assigns.page - 1, 1),
           socket.assigns.status,
           socket.assigns.step_type,
           socket.assigns.time_window,
           socket.assigns.video_status
         )
     )}
  end

  def handle_event("next_page", _params, socket) do
    next_page = min(socket.assigns.page + 1, max(socket.assigns.total_pages, 1))

    {:noreply,
     push_patch(socket,
       to:
         runs_path(
           next_page,
           socket.assigns.status,
           socket.assigns.step_type,
           socket.assigns.time_window,
           socket.assigns.video_status
         )
     )}
  end

  def handle_event(
        "show_performance",
        %{"metric" => metric},
        %{assigns: %{operations_enabled: true}} = socket
      )
      when metric in ~w(execution queue dependencies total encoding) do
    socket = assign(socket, breakdown: metric, selected_run_id: nil, error_details: nil)
    {:noreply, if(metric == "encoding", do: load_encoding(socket), else: socket)}
  end

  def handle_event("show_performance", _, socket), do: {:noreply, socket}

  def handle_event("close_performance", _, socket) do
    {:noreply, assign(socket, breakdown: nil, encoding: nil)}
  end

  def handle_event("show_errors", %{"run-id" => run_id} = params, socket) do
    run = Enum.find(socket.assigns.operations.attention_runs, &(&1.id == run_id))

    if socket.assigns.operations_enabled and run do
      errors = run_errors(run, true)
      step_id = params["step-id"]
      errors = if step_id, do: Enum.filter(errors, &(&1.step_id == step_id)), else: errors

      details = %{
        run_id: run.id,
        embed_id: run.public_embed_id || run.embed_hash,
        errors: errors,
        closable?: run.closable?
      }

      {:noreply, assign(socket, :error_details, details)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_errors", _params, socket) do
    {:noreply, assign(socket, :error_details, nil)}
  end

  def handle_event("close_unusable_source", %{"run-id" => run_id}, socket) do
    if socket.assigns.operations_enabled do
      case Resolution.close_unusable_source(run_id) do
        {:ok, _run} ->
          {:noreply,
           socket |> assign(:error_details, nil) |> load_operations(socket.assigns.page)}

        {:error, _reason} ->
          {:noreply, put_flash(socket, :error, gettext("Could not close this run."))}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("toggle_steps", %{"run-id" => run_id}, socket) do
    visible = Enum.any?(socket.assigns.operations.attention_runs, &(&1.id == run_id))

    cond do
      not visible ->
        {:noreply, socket}

      socket.assigns.selected_run_id == run_id ->
        handle_event("close_run", %{}, socket)

      true ->
        {:noreply,
         assign(socket, selected_run_id: run_id, all_steps: false, breakdown: nil, encoding: nil)}
    end
  end

  def handle_event("toggle_all_steps", _params, socket) do
    {:noreply, update(socket, :all_steps, &(!&1))}
  end

  def handle_event("close_run", _params, socket) do
    socket = assign(socket, :selected_run_id, nil)
    {:noreply, if(socket.assigns.pending_new_runs, do: load_operations(socket, 1), else: socket)}
  end

  def handle_event("retry_step", %{"run-id" => run_id, "step-id" => step_id}, socket) do
    socket = assign(socket, :retrying, {run_id, step_id})

    case Diagnostics.retry_step(run_id, step_id) do
      {:ok, _run} ->
        {:noreply,
         socket
         |> assign(:retrying, nil)
         |> load_operations(socket.assigns.page)
         |> put_flash(:info, gettext("Flow step retried"))}

      {:error, :video_deleted} ->
        {:noreply,
         socket
         |> assign(:retrying, nil)
         |> load_operations(socket.assigns.page)
         |> put_flash(:error, gettext("This video has been deleted."))}

      {:error, :subtree_in_progress} ->
        {:noreply,
         socket
         |> assign(:retrying, nil)
         |> put_flash(
           :error,
           gettext("This step cannot be retried while downstream work is still running.")
         )}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:retrying, nil)
         |> put_flash(:error, gettext("Could not retry flow step"))}
    end
  end

  def handle_event("recover_run", %{"run-id" => run_id}, socket) do
    socket = assign(socket, :recovering, run_id)

    case Diagnostics.recover_run(run_id) do
      {:ok, _run} ->
        {:noreply,
         socket
         |> assign(:recovering, nil)
         |> load_operations(socket.assigns.page)
         |> put_flash(:info, gettext("Flow recovery started"))}

      {:error, :video_deleted} ->
        {:noreply,
         socket
         |> assign(:recovering, nil)
         |> load_operations(socket.assigns.page)
         |> put_flash(:error, gettext("This video has been deleted."))}

      {:error, :subtree_in_progress} ->
        {:noreply,
         socket
         |> assign(:recovering, nil)
         |> put_flash(
           :error,
           gettext("This run cannot be recovered while downstream work is still running.")
         )}

      {:error, :nothing_to_recover} ->
        {:noreply,
         socket
         |> assign(:recovering, nil)
         |> put_flash(:error, gettext("No failed required steps can be recovered."))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:recovering, nil)
         |> put_flash(:error, gettext("Could not recover flow run"))}
    end
  end

  defp load_encoding(socket) do
    since = socket.assigns.performance.since
    context = %{current_user: socket.assigns.current_user, since: since}

    sections =
      for %{module: module} <- socket.assigns.execution_sections,
          function_exported?(module, :performance, 1),
          section = module.performance(context),
          do: section

    assign(socket, :encoding, %{
      sections: sections,
      metrics: Diagnostics.encoding_performance(since)
    })
  end

  # Providers receive only the visible page and can fetch step details for
  # the selected run in a single batch.
  defp executions(
         %{operations_enabled: true, operations: %{attention_runs: [_ | _] = runs}} = assigns
       ) do
    context = %{
      current_user: assigns.current_user,
      runs: runs,
      selected_run_id: assigns.selected_run_id
    }

    Enum.reduce(assigns.execution_sections, %{}, fn %{module: module}, acc ->
      Map.merge(acc, module.executions(context))
    end)
  end

  defp executions(_), do: %{}

  def render(assigns) do
    selected = Enum.find(assigns.operations.attention_runs, &(&1.id == assigns.selected_run_id))

    assigns =
      assign(assigns,
        executions: executions(assigns),
        selected_run: selected,
        issue_active: assigns.status in @issues
      )

    ~H"""
    <div class="h-full flex flex-col">
      <.title title={gettext("Runs")} />

      <div
        id="flow-runs-scroll"
        phx-hook="preserve_scroll"
        class="@container min-h-0 flex-1 overflow-y-auto"
      >
        <div class="mx-auto max-w-[100rem] px-3 pb-24 pt-6 @md:px-5 @3xl:px-8">
          <RunPerformance.overview
            performance={@performance}
            time_window={@time_window}
            filter_path={fn window -> runs_path(1, @status, @step_type, window, @video_status) end}
          />
          <div class="mt-6 flex flex-wrap items-center justify-between gap-2">
            <div class="flex items-center gap-3">
              <h2 class="text-sm font-medium text-stone-700">{gettext("Run history")}</h2>
              <.form for={%{}} id="run-issue-filter" phx-change="filter_issue" class="relative">
                <MaveCoreWeb.DashboardComponents.icon
                  name="hero-funnel"
                  class="pointer-events-none absolute left-2 top-1/2 size-3.5 -translate-y-1/2 text-stone-400"
                />
                <select
                  id="filter-issue"
                  name="issue"
                  aria-label={gettext("Filter by issue")}
                  class={[
                    "cursor-pointer appearance-none rounded-md border-0 py-1.5 pl-7 pr-6 text-xs font-medium",
                    if(@issue_active,
                      do: "bg-blue-50 text-blue-700",
                      else: "bg-stone-100 text-stone-600"
                    )
                  ]}
                >
                  <option value="all" selected={!@issue_active} disabled={!@issue_active}>
                    {if @issue_active,
                      do: gettext("Clear issue filter"),
                      else: gettext("Filter by issue")}
                  </option>
                  <option value="blocked" selected={@status == "blocked"}>
                    {gettext("Blocked videos")}
                  </option>
                  <option value="stalled" selected={@status == "stalled"}>
                    {gettext("Stalled runs")}
                  </option>
                  <option value="warnings" selected={@status == "warnings"}>
                    {gettext("Optional failures")}
                  </option>
                </select>
                <MaveCoreWeb.DashboardComponents.icon
                  name="hero-chevron-down"
                  class="pointer-events-none absolute right-2 top-1/2 size-3 -translate-y-1/2 text-stone-400"
                />
              </.form>
              <.link
                :if={@issue_active}
                id="clear-issue-filter"
                patch={runs_path(1, "all", @step_type, @time_window, @video_status)}
                aria-label={gettext("Clear issue filter")}
                title={gettext("Clear issue filter")}
                class="-ml-2 inline-flex size-7 items-center justify-center rounded-md text-stone-500 hover:bg-stone-100 hover:text-stone-800"
              >
                <MaveCoreWeb.DashboardComponents.icon name="hero-x-mark" class="size-4" />
              </.link>
            </div>
            <nav
              :if={@status not in ["blocked", "stalled"]}
              aria-label={gettext("Filter run history by video")}
              class="flex flex-wrap gap-1"
            >
              <.link
                :for={
                  {label, value} <- [
                    {gettext("Not deleted"), "existing"},
                    {gettext("Deleted"), "deleted"},
                    {gettext("All videos"), "all"}
                  ]
                }
                id={"video-filter-#{value}"}
                patch={runs_path(1, @status, @step_type, @time_window, value)}
                aria-current={if @video_status == value, do: "true", else: nil}
                class={[
                  "rounded-md px-2 py-1.5 text-xs transition @md:px-3",
                  @video_status == value && "bg-stone-100 font-medium text-stone-700",
                  @video_status != value && "text-stone-500 hover:bg-stone-100 hover:text-stone-700"
                ]}
              >
                {label}
              </.link>
            </nav>
          </div>

          <div
            :if={@step_type}
            class="mt-2 inline-flex items-center gap-3 rounded bg-stone-100 px-2.5 py-1.5 text-xs"
          >
            <div class="min-w-0 text-stone-500">
              <span title={@step_type}>{step_name(%{step_type: @step_type})}</span>
            </div>
            <.link
              patch={runs_path(1, @status, nil, @time_window, @video_status)}
              id="clear-step-filter"
              class="text-xs text-blue-500 hover:text-blue-600"
            >
              {gettext("Clear step")}
            </.link>
          </div>

          <div
            :if={@time_window}
            class="mt-2 inline-flex items-center gap-3 rounded bg-stone-100 px-2.5 py-1.5 text-xs"
          >
            <div class="min-w-0 text-stone-500">
              <span class="font-mono">{time_window_label(@time_window)}</span>
            </div>
            <.link
              patch={runs_path(1, @status, @step_type, nil, @video_status)}
              id="clear-time-filter"
              class="text-xs text-blue-500 hover:text-blue-600"
            >
              {gettext("Clear time")}
            </.link>
          </div>

          <div class="mt-2 grid grid-cols-4 items-stretch gap-1 @3xl:flex @3xl:flex-wrap @3xl:items-center @3xl:gap-3">
            <nav
              aria-label={gettext("Run status")}
              class="contents @3xl:flex @3xl:flex-wrap @3xl:items-center @3xl:gap-1"
            >
              <.ops_stat
                label={gettext("All runs")}
                value={@operations.status_counts.total}
                patch={runs_path(1, "all", @step_type, @time_window, @video_status)}
                active={@status == "all"}
              />
              <.ops_stat
                label={gettext("Queued")}
                value={@operations.status_counts.queued}
                patch={runs_path(1, "queued", @step_type, @time_window, @video_status)}
                active={@status == "queued"}
              />
              <.ops_stat
                label={gettext("Running")}
                value={@operations.status_counts.running}
                detail={
                  gettext(
                    "%{executing} executing · %{awaiting} awaiting work · %{published} playable/background",
                    executing: @operations.status_counts.executing,
                    awaiting: @operations.status_counts.awaiting_work,
                    published: @operations.status_counts.published_background
                  )
                }
                patch={runs_path(1, "running", @step_type, @time_window, @video_status)}
                active={@status == "running"}
              />
              <.ops_stat
                label={gettext("Succeeded")}
                value={@operations.status_counts.succeeded}
                patch={runs_path(1, "succeeded", @step_type, @time_window, @video_status)}
                active={@status == "succeeded"}
              />
              <.ops_stat
                label={gettext("Failed")}
                value={@operations.status_counts.failed}
                patch={runs_path(1, "failed", @step_type, @time_window, @video_status)}
                active={@status == "failed"}
                tone="error"
              />
              <.ops_stat
                label={gettext("Resolved")}
                value={@operations.status_counts.resolved}
                patch={runs_path(1, "resolved", @step_type, @time_window, @video_status)}
                active={@status == "resolved"}
              />
              <.ops_stat
                label={gettext("Cancelled")}
                value={@operations.status_counts.cancelled}
                patch={runs_path(1, "cancelled", @step_type, @time_window, @video_status)}
                active={@status == "cancelled"}
              />
            </nav>
          </div>

          <div :if={@operations.attention_runs == []} class="mt-6">
            <.info_box>{empty_history(@status)}</.info_box>
          </div>

          <.data_table_grid
            :if={@operations.attention_runs != []}
            id="flow-runs-table"
            class="mt-3"
            header_class="@4xl:grid"
            columns={flow_runs_grid_columns()}
            aria-label={gettext("Run history")}
          >
            <:header>
              <.data_table_grid_header_cell>{gettext("Status")}</.data_table_grid_header_cell>
              <.data_table_grid_header_cell>{gettext("Started")}</.data_table_grid_header_cell>
              <.data_table_grid_header_cell>{gettext("Embed / Space")}</.data_table_grid_header_cell>
              <.data_table_grid_header_cell>{gettext("Encoding")}</.data_table_grid_header_cell>
              <.data_table_grid_header_cell>{gettext("Steps")}</.data_table_grid_header_cell>
              <.data_table_grid_header_cell>
                {gettext("Duration")}
              </.data_table_grid_header_cell>
            </:header>

            <div
              :for={run <- @operations.attention_runs}
              :key={run.id}
              id={"run-entry-#{run.id}"}
              class="border-b border-stone-100 last:border-b-0"
            >
              <.data_table_grid_row
                id={"run-row-#{run.id}"}
                columns={flow_runs_grid_columns()}
                phx-click="toggle_steps"
                phx-value-run-id={run.id}
                aria-current={if @selected_run_id == run.id, do: "true"}
                class={[
                  "cursor-pointer items-start gap-y-3 transition-colors",
                  if(@selected_run_id == run.id,
                    do: "bg-blue-50/60 shadow-[inset_2px_0_0_var(--color-blue-500)]",
                    else: "hover:bg-stone-50"
                  )
                ]}
              >
                <.data_table_grid_cell content_class="min-w-0">
                  <button
                    id={"toggle-run-#{run.id}"}
                    type="button"
                    phx-click="toggle_steps"
                    phx-value-run-id={run.id}
                    aria-controls={"run-steps-#{run.id}"}
                    aria-expanded={to_string(@selected_run_id == run.id)}
                    class="flex max-w-full cursor-pointer items-center rounded text-left text-xs font-medium"
                    aria-label={
                      gettext("Run details for %{id}",
                        id: run.public_embed_id || run.embed_hash || short_id(run.id)
                      )
                    }
                    title={gettext("Run details")}
                  >
                    <span class={["inline-flex items-center gap-1.5", reason_class(run.reason)]}>
                      <span class={[
                        "size-1.5 shrink-0 rounded-full",
                        if(run.reason == :succeeded, do: "bg-emerald-500", else: "bg-current")
                      ]}></span>
                      <span class="first-letter:uppercase">{reason_label(run.reason)}</span>
                    </span>
                  </button>
                  <div
                    :if={run.published?}
                    class="mt-1 pl-3 text-[0.68rem] font-medium text-emerald-600"
                  >
                    {gettext("playable · background work")}
                  </div>
                </.data_table_grid_cell>

                <.data_table_grid_cell class="text-right @4xl:text-left">
                  <.run_time run={run} />
                </.data_table_grid_cell>

                <.data_table_grid_cell class="min-w-0">
                  <span
                    :if={run.video_deleted?}
                    id={"deleted-video-#{run.id}"}
                    class="mb-1 inline-flex rounded bg-stone-100 px-2 py-0.5 text-xs text-stone-500"
                  >
                    {gettext("Video deleted")}
                  </span>
                  <.run_embed_action
                    embed_hash={run.public_embed_id || run.embed_hash}
                    action={open_action(run)}
                  />
                  <div class="mt-1 truncate text-[0.68rem] text-stone-500" title={run.space_hash}>
                    {run.space_domain || run.space_hash || "—"}
                  </div>
                  <div
                    :if={run.reason != :warnings && (run.recoverable? || run.retry_step_id)}
                    class="mt-1 flex flex-wrap items-center gap-x-3 gap-y-1 text-xs"
                  >
                    <button
                      :if={run.recoverable?}
                      id={"recover-run-#{run.id}"}
                      type="button"
                      phx-click="recover_run"
                      phx-value-run-id={run.id}
                      class="text-blue-400 hover:text-blue-500 disabled:opacity-40"
                      disabled={@recovering == run.id}
                    >
                      {gettext("Recover")}
                    </button>
                    <button
                      :if={run.retry_step_id}
                      type="button"
                      phx-click="retry_step"
                      phx-value-run-id={run.id}
                      phx-value-step-id={run.retry_step_id}
                      class="text-stone-400 hover:text-stone-500 disabled:opacity-40"
                      disabled={@retrying == {run.id, run.retry_step_id}}
                    >
                      {gettext("Retry")}
                    </button>
                  </div>
                </.data_table_grid_cell>

                <.data_table_grid_cell content_class="flex flex-col items-end gap-1 @4xl:items-start">
                  <.execution_badge execution={@executions[run.id]} />
                  <.execution_badge
                    :for={source <- booster_sources(run.steps, @executions[run.id])}
                    execution={source}
                  />
                </.data_table_grid_cell>

                <.data_table_grid_cell>
                  <button
                    id={"step-summary-#{run.id}"}
                    type="button"
                    tabindex="-1"
                    phx-click="toggle_steps"
                    phx-value-run-id={run.id}
                    aria-controls={"run-steps-#{run.id}"}
                    aria-expanded={to_string(@selected_run_id == run.id)}
                    class="block w-full cursor-pointer text-left text-xs text-stone-500 hover:text-stone-700"
                  >
                    <span
                      id={"step-progress-#{run.id}"}
                      role="img"
                      aria-labelledby={"step-summary-label-#{run.id}"}
                      class="mb-2 mt-1 flex h-1.5 w-full gap-px overflow-hidden rounded-sm bg-stone-100"
                    >
                      <span
                        :for={step <- run.steps}
                        :key={step.step_id}
                        id={"step-progress-#{run.id}-#{step.step_id}"}
                        data-status={step.step_status}
                        title={"#{step.step_id}: #{step.step_status}"}
                        class={[
                          "h-full min-w-0 flex-1 transition-colors",
                          step_progress_class(display_status(run, step))
                        ]}
                      ></span>
                    </span>
                    <span
                      id={"step-summary-label-#{run.id}"}
                      class="flex flex-wrap items-center gap-x-2 gap-y-1"
                    >
                      <span>{gettext("%{done}/%{total} done",
                        done: step_count(run.steps, ["succeeded", "skipped"]),
                        total: length(run.steps)
                      )}</span>
                      <span
                        :for={summary <- step_status_summary(run)}
                        class={summary.class}
                      >
                        {summary.label}
                      </span>
                    </span>
                  </button>
                  <div :if={run.active_steps != []} class="mt-1 space-y-1">
                    <div
                      :for={step <- Enum.take(run.active_steps, 3)}
                      :key={step.step_id}
                      id={"active-step-#{run.id}-#{step.step_id}"}
                      class="flex min-w-0 items-center justify-between gap-2 text-xs"
                    >
                      <span class="truncate text-stone-600" title={step.step_id}>{step_name(step)}</span>
                      <span
                        class="shrink-0 tabular-nums text-blue-500"
                        title={execution_progress_label(step.execution_metadata)}
                      >
                        {execution_progress_label(step.execution_metadata, :compact)}
                      </span>
                    </div>
                    <span
                      :if={length(run.active_steps) > 3}
                      class="text-xs text-stone-400"
                    >
                      {gettext("+%{count} running", count: length(run.active_steps) - 3)}
                    </span>
                  </div>
                </.data_table_grid_cell>

                <.data_table_grid_cell class="text-xs tabular-nums text-stone-600">
                  <.run_timing run={run} />
                </.data_table_grid_cell>

                <.data_table_grid_cell
                  :if={run.reason != :warnings && run_errors(run) != []}
                  class="col-span-full"
                >
                  <div
                    id={"run-errors-#{run.id}"}
                    class="flex items-center justify-between gap-3 rounded bg-red-50/70 px-3 py-2 text-xs"
                  >
                    <div
                      :for={error <- Enum.take(run_errors(run), 1)}
                      class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 @3xl:flex-nowrap"
                    >
                      <div
                        :if={error.step_id}
                        class="max-w-full shrink-0 truncate font-mono text-[0.68rem] text-red-700"
                      >
                        {error.step_id}
                      </div>
                      <.error_preview
                        id={"show-errors-#{run.id}"}
                        run_id={run.id}
                        message={error.message}
                      />
                    </div>
                    <button
                      :if={length(run_errors(run)) > 1}
                      id={"more-errors-#{run.id}"}
                      type="button"
                      phx-click="show_errors"
                      phx-value-run-id={run.id}
                      class="shrink-0 cursor-pointer text-red-600 hover:text-red-700"
                    >
                      {gettext("+%{count} more", count: length(run_errors(run)) - 1)}
                    </button>
                  </div>
                </.data_table_grid_cell>
              </.data_table_grid_row>
            </div>
          </.data_table_grid>
        </div>
      </div>

      <RunPerformance.panel
        :if={@breakdown && !@error_details}
        performance={@performance}
        metric={@breakdown}
        encoding={@encoding}
        step_type={@step_type}
        filter_path={fn type -> runs_path(1, @status, type, @time_window, @video_status) end}
      />
      <.run_panel
        :if={@selected_run && !@error_details}
        run={@selected_run}
        all_steps={@all_steps}
        executions={@executions}
        sections={@extra_run_sections}
        current_user={@current_user}
        retrying={@retrying}
        step_type={@step_type}
      />
      <.modal
        :if={@error_details}
        id="run-error-details"
        show={true}
        title={gettext("Errors")}
        on_cancel={JS.push("close_errors")}
      >
        <div class="mb-5 flex items-start justify-between gap-3">
          <div class="min-w-0">
            <div class="break-all font-mono text-xs text-stone-600">{@error_details.embed_id}</div>
            <div class="mt-1 break-all font-mono text-[0.68rem] text-stone-400">
              {@error_details.run_id}
            </div>
          </div>
          <button
            id="close-error-details"
            type="button"
            phx-click="close_errors"
            class="cursor-pointer text-stone-400 hover:text-stone-600"
            aria-label={gettext("Close")}
          >
            <MaveCoreWeb.DashboardComponents.icon name="hero-x-mark" class="size-5" />
          </button>
        </div>
        <div class="space-y-6">
          <div :for={{error, index} <- Enum.with_index(@error_details.errors)}>
            <div class="mb-1 flex items-center justify-between gap-2">
              <div class="break-all font-mono text-xs font-medium text-red-600">
                {error.step_id || gettext("Run")}
              </div>
              <.copy_button target={"error-detail-#{index}"} />
            </div>
            <pre
              id={"error-detail-#{index}"}
              class="max-h-72 overflow-auto whitespace-pre-wrap break-words rounded bg-stone-50 p-3 font-mono text-xs text-stone-600 select-text [overflow-wrap:anywhere]"
            >{error.message}</pre>
          </div>
        </div>
        <button
          :if={@error_details.closable?}
          id="close-unusable-source"
          type="button"
          phx-click="close_unusable_source"
          phx-value-run-id={@error_details.run_id}
          data-confirm={
            gettext(
              "Close this failure because its source is missing, empty or unusable? The run and errors will remain in history."
            )
          }
          class="mt-5 cursor-pointer text-xs text-stone-500 hover:text-stone-700"
        >
          {gettext("Close as unusable source")}
        </button>
      </.modal>

      <%= if @operations.total_entries > 0 do %>
        <.footer page={@page} total_pages={@total_pages} />
      <% else %>
        <.footer />
      <% end %>
    </div>
    """
  end

  defp run_time(assigns) do
    assigns = assign(assigns, :timestamp, assigns.run.started_at || assigns.run.inserted_at)

    ~H"""
    <time
      :if={@timestamp}
      datetime={DateTime.to_iso8601(@timestamp)}
      title={if @run.started_at, do: gettext("Started"), else: gettext("Queued")}
      class="block text-xs tabular-nums text-stone-700"
    >
      {Calendar.strftime(@timestamp, "%d %b %Y")}
      <span class="mt-1 block whitespace-nowrap text-[0.68rem] text-stone-500">
        {Calendar.strftime(@timestamp, "%H:%M:%S UTC")}
      </span>
    </time>
    """
  end

  defp execution_badge(assigns) do
    ~H"""
    <div :if={@execution[:label]} class="max-w-full text-right text-xs @4xl:text-left">
      <div class="flex items-center gap-1 font-medium text-stone-700">
        <MaveCoreWeb.DashboardComponents.icon
          name={@execution[:icon] || "hero-cpu-chip"}
          class="size-3.5 shrink-0 text-stone-400"
        />
        <span class="truncate">{@execution.label}</span>
      </div>
      <div
        :if={@execution[:detail]}
        title={@execution[:title] || @execution.detail}
        class="mt-1 truncate text-[0.68rem] text-stone-500"
      >
        {@execution.detail}
      </div>
    </div>
    """
  end

  defp run_panel(assigns) do
    run = assigns.run

    assigns =
      assign(assigns,
        groups: Enum.with_index(panel_groups(run, assigns.all_steps)),
        step_preview_limit: @step_preview_limit,
        step_count: length(run.steps),
        step_types: Enum.frequencies_by(run.steps, & &1.step_type),
        boosters: booster_sources(run.steps, assigns.executions[run.id]),
        execution: assigns.executions[run.id]
      )

    ~H"""
    <.modal
      id="run-details"
      show={true}
      title={gettext("Run details")}
      compact={true}
      interactive_background={true}
      panel_class="relative w-full sm:max-w-[34rem]"
      on_cancel={JS.push("close_run")}
    >
      <button
        id="close-run"
        phx-mounted={JS.push_focus() |> JS.focus()}
        phx-remove={JS.pop_focus()}
        type="button"
        phx-click="close_run"
        aria-label={gettext("Close run details")}
        class="absolute right-4 top-3.5 flex size-9 cursor-pointer items-center justify-center rounded-md text-stone-500 hover:bg-stone-200"
      >
        <MaveCoreWeb.DashboardComponents.icon name="hero-x-mark" class="size-5" />
      </button>
      <aside
        id={"run-steps-#{@run.id}"}
        aria-label={gettext("Run details")}
        class="h-full overflow-y-auto overscroll-contain pb-6 text-xs text-stone-600"
      >
        <div class="flex items-start justify-between gap-4 py-5">
          <div class="min-w-0">
            <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
              <span class="truncate font-mono text-sm text-stone-800 select-text">
                {@run.public_embed_id || @run.embed_hash || short_id(@run.id)}
              </span>
              <span class={["flex items-center gap-1.5 font-medium", reason_class(@run.reason)]}>
                <span class={[
                  "size-1.5 rounded-full",
                  if(@run.reason == :succeeded, do: "bg-emerald-500", else: "bg-current")
                ]} />
                <span class="first-letter:uppercase">{reason_label(@run.reason)}</span>
              </span>
            </div>
            <div class="mt-1 truncate text-stone-500">{@run.space_domain || @run.space_hash}</div>
            <div :if={@run.published?} class="mt-1 text-emerald-600">
              {gettext("Playable · background work")}
            </div>
          </div>
          <div class="shrink-0 text-right"><.run_time run={@run} /></div>
        </div>

        <dl class="mb-4 flex gap-x-6 text-stone-500 sm:gap-x-10">
          <div class="shrink-0">
            <dt>{gettext("Duration")}</dt>
            <dd class="mt-1 text-lg font-medium tabular-nums text-stone-800">
              {format_duration(@run.run_duration_ms)}
            </dd>
          </div>
          <div class="shrink-0">
            <dt>{gettext("Steps")}</dt>
            <dd class="mt-1 text-lg font-medium tabular-nums text-stone-800">
              {step_count(@run.steps, ["succeeded", "skipped"])}<span class="font-normal text-stone-400"> / {@step_count}</span>
            </dd>
          </div>
          <div
            :if={@execution[:label] || @boosters != []}
            class="min-w-0"
          >
            <dt>{gettext("Encoding")}</dt>
            <dd class="mt-1 flex min-h-7 flex-wrap items-center gap-1.5">
              <span
                :if={@execution[:label]}
                class="min-w-0 truncate text-sm font-medium text-stone-800"
                title={@execution[:title] || @execution[:label]}
              >{@execution[:detail] || @execution[:label]}</span>
              <.execution_badge :for={source <- @boosters} execution={source} />
            </dd>
          </div>
        </dl>
        <.run_timing run={@run} details={true} />
        <div :if={@run.error && !Enum.any?(@run.steps, & &1.error)} class="mt-4">
          <.error_preview id={"panel-error-#{@run.id}"} run_id={@run.id} message={@run.error} />
        </div>
        <div id={"panel-steps-#{@run.id}"} class="mt-5">
          <section :for={{{heading, steps}, index} <- @groups} class="mb-4">
            <div class="flex min-h-10 items-center justify-between gap-2 border-b border-stone-200">
              <h3 class="font-medium text-sm text-stone-800">{heading}</h3>
              <button
                :if={index == 0 && @step_count > @step_preview_limit}
                id={"toggle-all-steps-#{@run.id}"}
                type="button"
                phx-click="toggle_all_steps"
                aria-expanded={to_string(@all_steps)}
                aria-controls={"panel-steps-#{@run.id}"}
                class="cursor-pointer rounded-md bg-stone-100 px-2.5 py-1.5 text-xs font-medium text-stone-600 hover:bg-stone-200"
              >{if @all_steps,
                do: gettext("Overview"),
                else: gettext("All steps (%{count})", count: @step_count)}</button>
            </div>
            <ol class="divide-y divide-stone-100">
              <li
                :for={step <- steps}
                :key={step.step_id}
                id={"run-step-#{@run.id}-#{step.step_id}"}
                class={[@step_type == step.step_type && "bg-blue-50/60"]}
              >
                <.panel_step
                  run={@run}
                  step={step}
                  label={panel_step_name(step, @step_types)}
                  execution={@executions[{@run.id, step.step_id}]}
                  retrying={@retrying}
                />
                <.error_preview
                  :if={step.error}
                  id={"show-step-error-#{@run.id}-#{step.step_id}"}
                  run_id={@run.id}
                  step_id={step.step_id}
                  message={step.error}
                />
              </li>
            </ol>
          </section>
        </div>
        <.live_component
          :for={section <- @sections}
          module={section.module}
          id={"#{section.id}-#{@run.id}"}
          run={@run}
          current_user={@current_user}
        />
        <div class="flex flex-wrap items-center gap-x-3 gap-y-2 border-t border-stone-100 py-4 text-[0.68rem] text-stone-500">
          <span class="min-w-0 truncate">{@run.template_slug || gettext("custom")}<span :if={
            @run.flow_version_number
          }> v{@run.flow_version_number}</span></span>
          <span class="truncate font-mono select-text" title={gettext("Run ID")}>{@run.id}</span>
          <.inspection_actions actions={inspection_actions_for(@run)} />
        </div>
      </aside>
    </.modal>
    """
  end

  defp panel_step(assigns) do
    step = assigns.step

    assigns =
      assign(assigns,
        interval: execution_interval(assigns.run, step),
        display_status: display_status(assigns.run, step),
        progress: execution_progress_percent(step.execution_metadata, step.step_status),
        stopped:
          assigns.run.status not in ["running", "queued"] &&
            step.step_status in ["queued", "scheduled"]
      )

    ~H"""
    <details
      id={"step-details-#{@run.id}-#{@step.step_id}"}
      phx-mounted={JS.ignore_attributes("open")}
      class="group/step"
    >
      <summary class="grid min-h-11 cursor-pointer grid-cols-[minmax(0,1.35fr)_minmax(0,1fr)_3.25rem_1rem] list-none items-center gap-x-2 py-2.5 hover:bg-stone-50 group-open/step:bg-stone-50 sm:gap-x-4 [&::-webkit-details-marker]:hidden">
        <span class="flex min-w-0 items-center gap-2">
          <span
            class={["size-1.5 shrink-0 rounded-full", step_progress_class(@display_status)]}
            title={@step.step_status}
          ></span>
          <span class="truncate font-medium text-stone-700" title={@step.step_id}>{@label}</span>
        </span>
        <span
          :if={@progress}
          class="flex items-center gap-2 text-blue-600"
          title={execution_progress_label(@step.execution_metadata)}
        >
          <span class="h-1.5 grow overflow-hidden rounded-sm bg-stone-100">
            <span
              class="block h-full bg-blue-500 transition-[width] duration-300"
              style={"width: #{@progress}%"}
            />
          </span>
          {execution_progress_label(@step.execution_metadata, :compact)}
        </span>
        <span
          :if={@interval && !@progress}
          class="relative h-1.5 overflow-hidden rounded-sm bg-stone-100"
          title={
            gettext("Execution %{from}–%{to}",
              from: format_duration(@interval.from),
              to: format_duration(@interval.to)
            )
          }
        >
          <span
            class={[
              "absolute inset-y-0 min-w-px rounded-sm",
              interval_class(@display_status)
            ]}
            data-from-ms={@interval.from}
            data-to-ms={@interval.to}
            style={"left: #{@interval.left}%; width: #{@interval.width}%"}
          ></span>
        </span>
        <span
          :if={!@interval && !@progress}
          class="min-w-0 truncate text-right text-[0.68rem] text-stone-500 first-letter:uppercase"
        >
          {if @stopped, do: gettext("Not run"), else: @step.step_status}
        </span>
        <span class="text-right tabular-nums text-stone-600" title={gettext("Execution time")}>
          {format_duration(@step.step_execution_ms)}
        </span>
        <span class="flex items-center justify-center text-stone-400 group-hover/step:text-stone-700">
          <MaveCoreWeb.DashboardComponents.icon
            name="hero-plus"
            class="size-3.5 group-open/step:hidden"
          />
          <MaveCoreWeb.DashboardComponents.icon
            name="hero-minus"
            class="hidden size-3.5 group-open/step:block"
          />
        </span>
        <span class="sr-only">{@step.step_status}</span>
      </summary>
      <div class="space-y-3 pb-4 pl-3.5 pr-2 pt-3">
        <div class="flex flex-wrap items-baseline gap-x-2 gap-y-1 text-[0.68rem] text-stone-500">
          <span class="max-w-full break-all font-mono select-text" title={@step.step_type}>
            {@step.step_id}
          </span>
          <span class={["first-letter:uppercase", step_status_class(@display_status)]}>{@step.step_status}</span>
          <span>{gettext("attempt")} {@step.step_attempt || 0}</span>
          <span :if={@progress} class="text-blue-600">{execution_progress_label(
            @step.execution_metadata
          )}</span>
        </div>
        <div
          :if={is_integer(@step.step_ready_total_ms) && !@stopped}
          class="tabular-nums text-[0.68rem] text-stone-500"
        >
          <.timing_bar timing={@step} id={"step-timing-#{@run.id}-#{@step.step_id}"} />
          <div class="flex flex-wrap items-baseline justify-between gap-x-3">
            <span>{timing_total(@step)}</span>
            <.timing_legend timing={@step} id={"step-timing-legend-#{@run.id}-#{@step.step_id}"} />
          </div>
        </div>
        <div>
          <.step_executor step={@step} execution={@execution} />
          <div
            :if={ffmpeg_performance_label(@step.execution_metadata)}
            class="mt-1 text-[0.68rem] text-stone-500"
          >
            {ffmpeg_performance_label(@step.execution_metadata)}
          </div>
        </div>
        <div class="flex flex-wrap items-center gap-3 text-xs">
          <.inspection_actions actions={inspection_actions_for(@run, @step)} />
          <button
            :if={not @run.video_deleted? and retryable_step?(@step)}
            id={"retry-step-#{@run.id}-#{@step.step_id}"}
            type="button"
            phx-click="retry_step"
            phx-value-run-id={@run.id}
            phx-value-step-id={@step.step_id}
            class="ml-auto cursor-pointer rounded-md bg-stone-100 px-2.5 py-1.5 font-medium text-stone-600 hover:bg-stone-200 disabled:opacity-40"
            disabled={@retrying == {@run.id, @step.step_id}}
          >{gettext("Retry")}</button>
        </div>
      </div>
    </details>
    """
  end

  # Execution time excludes time spent waiting for other, possibly parallel steps.
  defp panel_groups(%{steps: steps}, true), do: [{gettext("All steps"), steps}]

  defp panel_groups(%{steps: steps}, false) when length(steps) <= @step_preview_limit do
    [{gettext("Steps"), Enum.sort_by(steps, &step_priority/1)}]
  end

  defp panel_groups(run, false) do
    {failed, rest} = Enum.split_with(run.steps, &(&1.step_status == "failed"))
    {running, rest} = Enum.split_with(rest, &(&1.step_status == "executing"))
    {selected, rest} = Enum.split_with(rest, &(&1.step_type == run.selected_step_type))

    longest =
      rest
      |> Enum.filter(&is_integer(&1.step_execution_ms))
      |> Enum.sort_by(& &1.step_execution_ms, :desc)
      |> Enum.take(@step_preview_limit)

    [
      {if(run.reason == :warnings, do: gettext("Optional failures"), else: gettext("Failed")),
       Enum.sort_by(failed, &step_priority/1)},
      {gettext("Running"), running},
      {gettext("Selected steps"), selected},
      {gettext("Longest steps"), longest}
    ]
    |> Enum.reject(fn {_, steps} -> steps == [] end)
    |> case do
      [] -> [{gettext("Steps"), Enum.take(run.steps, @step_preview_limit)}]
      groups -> groups
    end
  end

  defp step_priority(%{step_status: "failed", error: error}),
    do: if(secondary_error?(error || ""), do: 1, else: 0)

  defp step_priority(%{step_status: "executing"}), do: 2
  defp step_priority(_), do: 3

  defp panel_step_name(step, counts) do
    if counts[step.step_type] > 1 do
      step.step_id
      |> Phoenix.Naming.humanize()
      |> String.replace(~r/\b(hls|avif|sd|hd|uhd|webp|h264|hevc|av1)\b/i, &String.upcase/1)
    else
      step_name(step)
    end
  end

  defp execution_interval(
         %{started_at: %DateTime{} = start, run_duration_ms: total},
         %{started_at: %DateTime{} = started_at, step_execution_ms: ms}
       )
       when is_integer(total) and total > 0 and is_integer(ms) do
    from = DateTime.diff(started_at, start, :millisecond) |> max(0) |> min(total)
    to = min(from + ms, total)

    %{
      from: from,
      to: to,
      left: duration_percent(from, total),
      width: duration_percent(to - from, total)
    }
  end

  defp execution_interval(_, _), do: nil

  defp step_executor(assigns) do
    assigns =
      assign(assigns,
        detail: execution_detail(assigns.step.execution_metadata),
        label: execution_label(assigns.step.execution_metadata)
      )

    ~H"""
    <div class="mt-1 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-[0.68rem] text-stone-500">
      <span class="sr-only">{gettext("Executor")}</span>
      <span :if={!@execution[:label] && @label != "-"} class="truncate" title={@label}>{@label}</span>
      <span :if={@execution[:label] && !@execution[:details]} class="truncate">{@execution.label} · {@execution[
        :detail
      ]}</span>
      <.execution_badge :for={source <- booster_sources([@step], @execution)} execution={source} />
      <span :if={@detail != "-"} class="truncate" title={@detail}>{@detail}</span>
    </div>
    {@execution[:details]}
    """
  end

  defp flow_runs_grid_columns do
    "grid-cols-[minmax(0,1.05fr)_minmax(0,1fr)] @4xl:grid-cols-[7.5rem_7.5rem_minmax(9rem,1.15fr)_minmax(7rem,1fr)_minmax(8rem,1.1fr)_minmax(7rem,1fr)]"
  end

  defp retryable_step?(%{step_status: status}) when status in ["failed", "succeeded"], do: true
  defp retryable_step?(_step), do: false

  attr(:label, :string, required: true)
  attr(:value, :integer, required: true)
  attr(:tone, :string, default: "neutral")
  attr(:patch, :string, required: true)
  attr(:active, :boolean, default: false)
  attr(:detail, :string, default: nil)

  defp ops_stat(assigns) do
    ~H"""
    <.link
      patch={@patch}
      title={@detail}
      aria-current={if @active, do: "page", else: nil}
      class={[
        "inline-flex flex-col-reverse items-center justify-center gap-0.5 rounded-md px-1 py-1 text-[0.68rem] transition @3xl:flex-row @3xl:gap-2 @3xl:px-3 @3xl:py-2 @3xl:text-xs",
        @active && "bg-stone-100 font-medium text-stone-800",
        !@active && "text-stone-500 hover:bg-stone-50 hover:text-stone-700"
      ]}
    >
      <span>{@label}</span>
      <span class={[
        "tabular-nums",
        @tone == "error" && @value > 0 && "text-red-600",
        @tone != "error" && "text-stone-500"
      ]}>
        {format_count(@value)}
      </span>
    </.link>
    """
  end

  attr(:embed_hash, :string, default: nil)
  attr(:action, :map, default: nil)

  # An empty binding keeps the row's click handler out of native embed navigation.
  defp run_embed_action(%{embed_hash: embed_hash, action: %{method: :post, to: to}} = assigns)
       when is_binary(embed_hash) and embed_hash != "" and is_binary(to) do
    hidden = Map.get(assigns.action, :hidden, [])
    assigns = assign(assigns, :hidden, hidden)

    ~H"""
    <.form for={%{}} action={@action.to} method="post" class="min-w-0">
      <input :for={{name, value} <- @hidden} type="hidden" name={name} value={value} />
      <button
        type="submit"
        phx-click=""
        title={@embed_hash}
        class="block max-w-full cursor-pointer truncate font-mono text-xs text-blue-500 hover:text-blue-600"
      >
        {@embed_hash}
      </button>
    </.form>
    """
  end

  defp run_embed_action(%{embed_hash: embed_hash, action: %{method: :get, to: to}} = assigns)
       when is_binary(embed_hash) and embed_hash != "" and is_binary(to) do
    ~H"""
    <.link
      navigate={@action.to}
      phx-click=""
      title={@embed_hash}
      class="block w-fit max-w-full cursor-pointer truncate font-mono text-xs text-blue-500 hover:text-blue-600"
    >
      {@embed_hash}
    </.link>
    """
  end

  defp run_embed_action(assigns) do
    ~H"""
    <div class="truncate font-mono text-xs text-stone-600">{@embed_hash || "-"}</div>
    """
  end

  attr(:actions, :list, default: [])

  defp inspection_actions(assigns) do
    ~H"""
    <.link
      :for={action <- @actions}
      :if={is_binary(Map.get(action, :to))}
      href={action.to}
      target={Map.get(action, :target) || "_blank"}
      rel="noopener noreferrer"
      class="text-blue-400 hover:text-blue-500"
    >
      {Map.get(action, :label) || gettext("Inspect")}
    </.link>
    """
  end

  defp maybe_subscribe_flow_events(%{assigns: %{operations_enabled: true}} = socket) do
    if connected?(socket) do
      :ok = FlowEvents.subscribe()
      Process.send_after(self(), :refresh_dashboard, :timer.minutes(1))
    end

    socket
  end

  defp maybe_subscribe_flow_events(socket), do: socket

  defp load_operations(socket, page) do
    operations =
      Diagnostics.global_diagnostics(
        include_performance: false,
        page: page,
        limit: @per_page,
        status: socket.assigns.status,
        step_type: socket.assigns.step_type,
        time_window: socket.assigns.time_window,
        video_status: socket.assigns.video_status
      )

    socket
    |> assign(:operations, operations)
    |> assign(:pending_new_runs, false)
    |> assign(:page, operations.page)
    |> assign(:total_pages, operations.total_pages)
  end

  defp refresh_operation_run(%{assigns: %{operations: nil}} = socket, _flow_run_id, _payload) do
    load_operations(socket, socket.assigns.page)
  end

  defp refresh_operation_run(socket, flow_run_id, payload) do
    operations = socket.assigns.operations
    current_run = Enum.find(operations.attention_runs, &(&1.id == flow_run_id))

    if current_run do
      operation =
        Diagnostics.run_diagnostics(flow_run_id,
          status: socket.assigns.status,
          step_type: socket.assigns.step_type,
          time_window: socket.assigns.time_window,
          video_status: socket.assigns.video_status
        )

      operations =
        case operation do
          nil -> remove_attention_run(operations, current_run, Map.get(payload, "status"))
          operation -> replace_attention_run(operations, current_run, operation)
        end

      assign(socket, :operations, operations)
    else
      maybe_show_new_run(socket, flow_run_id, payload)
    end
  end

  # Only an actual start can add a row. Progress and late events for older
  # pages must not shift history, and a focused run must stay in view.
  defp maybe_show_new_run(
         %{assigns: %{page: 1, status: status, selected_run_id: selected}} = socket,
         _id,
         %{"status" => "running"}
       )
       when not is_nil(selected) and status in ["all", "running"],
       do: assign(socket, :pending_new_runs, true)

  defp maybe_show_new_run(
         %{
           assigns:
             %{
               operations_enabled: true,
               page: 1,
               status: status,
               step_type: nil,
               time_window: nil,
               selected_run_id: nil
             } = assigns
         } = socket,
         id,
         %{"status" => "running"}
       )
       when status in ["all", "running"] do
    operations = assigns.operations

    with %{inserted_at: started} = run <-
           Diagnostics.run_diagnostics(id, status: "running", video_status: assigns.video_status),
         :gt <- DateTime.compare(started, operations.generated_at) do
      total = operations.total_entries + 1
      pages = ceil(total / @per_page)
      counts = operations.status_counts
      counts = %{counts | total: counts.total + 1, running: counts.running + 1}

      updated = %{
        operations
        | attention_runs: Enum.take([run | operations.attention_runs], @per_page),
          total_entries: total,
          total_pages: pages,
          status_counts: adjust_activity(counts, run, 1)
      }

      assign(socket, operations: updated, total_pages: pages)
    else
      _ -> socket
    end
  end

  defp maybe_show_new_run(socket, _, _), do: socket

  defp replace_attention_run(operations, current_run, updated_run) do
    attention_runs =
      Enum.map(operations.attention_runs, fn run ->
        if run.id == updated_run.id, do: updated_run, else: run
      end)

    operations
    |> Map.put(:attention_runs, attention_runs)
    |> Map.update!(:status_counts, fn counts ->
      counts |> adjust_activity(current_run, -1) |> adjust_activity(updated_run, 1)
    end)
    |> adjust_status_counts(current_run.status, updated_run.status)
  end

  defp remove_attention_run(operations, current_run, updated_status) do
    attention_runs = Enum.reject(operations.attention_runs, &(&1.id == current_run.id))

    operations
    |> Map.put(:attention_runs, attention_runs)
    |> Map.update(:total_entries, 0, &max(&1 - 1, 0))
    |> Map.update!(:status_counts, &adjust_activity(&1, current_run, -1))
    |> adjust_status_counts(current_run.status, updated_status)
  end

  defp adjust_activity(counts, %{status: "running"} = run, delta) do
    keys = if run.active_steps == [], do: [:awaiting_work, :waiting], else: [:executing]
    keys = if run.published?, do: [:published_background | keys], else: keys
    Enum.reduce(keys, counts, fn key, acc -> Map.update!(acc, key, &max(&1 + delta, 0)) end)
  end

  defp adjust_activity(counts, _, _), do: counts

  defp adjust_status_counts(operations, status, status), do: operations

  defp adjust_status_counts(operations, old_status, new_status)
       when is_binary(old_status) and is_binary(new_status) do
    Map.update!(operations, :status_counts, fn counts ->
      counts
      |> bump_status_count(old_status, -1)
      |> bump_status_count(new_status, 1)
    end)
  end

  defp adjust_status_counts(operations, _old_status, _new_status), do: operations

  defp bump_status_count(counts, status, delta) do
    case status_count_key(status) do
      nil -> counts
      key -> Map.update!(counts, key, &max(&1 + delta, 0))
    end
  end

  defp status_count_key("queued"), do: :queued
  defp status_count_key("running"), do: :running
  defp status_count_key("succeeded"), do: :succeeded
  defp status_count_key("failed"), do: :failed
  defp status_count_key("resolved"), do: :resolved
  defp status_count_key("cancelled"), do: :cancelled
  defp status_count_key(_status), do: nil

  defp runs_path(page, status, step_type, time_window, video_status) do
    params =
      %{}
      |> maybe_put("page", page, page > 1)
      |> maybe_put("status", status, status != "all")
      |> maybe_put("video_status", video_status, video_status != "existing")
      |> maybe_put("step_type", step_type, is_binary(step_type) and step_type != "")
      |> maybe_put(
        "time_from",
        time_window_from(time_window),
        match?({%DateTime{}, %DateTime{}}, time_window)
      )
      |> maybe_put(
        "time_to",
        time_window_to(time_window),
        match?({%DateTime{}, %DateTime{}}, time_window)
      )

    case URI.encode_query(params) do
      "" -> "/flow/runs"
      encoded -> "/flow/runs?#{encoded}"
    end
  end

  defp maybe_put(params, key, value, true), do: Map.put(params, key, value)
  defp maybe_put(params, _key, _value, false), do: params

  defp video_filter(status, _) when status in ["blocked", "stalled"], do: "existing"
  defp video_filter(_, videos) when videos in ["all", "existing", "deleted"], do: videos
  defp video_filter(_, _), do: "existing"

  defp empty_history("blocked"), do: gettext("No blocked videos in this selection.")
  defp empty_history("stalled"), do: gettext("No stalled runs in this selection.")
  defp empty_history("warnings"), do: gettext("No optional failures in this selection.")
  defp empty_history(_), do: gettext("No runs match your current filter.")

  defp parse_status(status) when status in @statuses, do: status
  defp parse_status(_status), do: "all"

  defp parse_step_type(step_type) when is_binary(step_type) do
    step_type = String.trim(step_type)

    if step_type == "" or String.length(step_type) > 160 do
      nil
    else
      step_type
    end
  end

  defp parse_step_type(_step_type), do: nil

  defp parse_time_window(from, to) when is_binary(from) and is_binary(to) do
    with {from_unix, ""} <- Integer.parse(from),
         {to_unix, ""} <- Integer.parse(to),
         {:ok, from_datetime} <- DateTime.from_unix(from_unix),
         {:ok, to_datetime} <- DateTime.from_unix(to_unix),
         :lt <- DateTime.compare(from_datetime, to_datetime) do
      {from_datetime, to_datetime}
    else
      _invalid -> nil
    end
  end

  defp parse_time_window(_from, _to), do: nil

  defp parse_page(page) when is_binary(page) do
    case Integer.parse(page) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> 1
    end
  end

  defp parse_page(_page), do: 1

  defp reason_label(:later_succeeded), do: gettext("Later succeeded")
  defp reason_label(:source_unusable), do: gettext("Source unusable")
  defp reason_label(:failed), do: gettext("failed")
  defp reason_label(:warnings), do: gettext("Warnings")
  defp reason_label(:stale_step), do: gettext("stale step")
  defp reason_label(:stale_run), do: gettext("stale run")
  defp reason_label(:executing), do: gettext("running")
  defp reason_label(:waiting), do: gettext("waiting")
  defp reason_label(:cancelled), do: gettext("cancelled")
  defp reason_label(:succeeded), do: gettext("succeeded")
  defp reason_label(_reason), do: gettext("attention")

  defp reason_class(:failed), do: "text-red-500"
  defp reason_class(:warnings), do: "text-amber-700"
  defp reason_class(reason) when reason in [:stale_step, :stale_run], do: "text-amber-500"
  defp reason_class(:executing), do: "text-blue-700"
  defp reason_class(:waiting), do: "text-amber-700"
  defp reason_class(:succeeded), do: "text-stone-600"
  defp reason_class(_reason), do: "text-stone-400"

  defp display_status(%{reason: :warnings}, %{step_status: "failed"}), do: :warning
  defp display_status(_run, step), do: step.step_status

  defp interval_class(:warning), do: "bg-amber-400"
  defp interval_class("failed"), do: "bg-red-400"
  defp interval_class(_), do: "bg-blue-400/80"

  defp step_status_class(:warning), do: "text-amber-700"
  defp step_status_class("failed"), do: "text-red-500"
  defp step_status_class(status) when status in ["scheduled", "executing"], do: "text-blue-500"
  defp step_status_class("queued"), do: "text-amber-500"
  defp step_status_class("succeeded"), do: "text-stone-500"
  defp step_status_class(_status), do: "text-stone-400"

  defp short_id(id) when is_binary(id), do: String.slice(id, 0, 8)
  defp short_id(_id), do: "-"

  defp step_progress_class("succeeded"), do: "bg-emerald-400"
  defp step_progress_class("executing"), do: "bg-blue-500"
  defp step_progress_class("scheduled"), do: "bg-blue-300"
  defp step_progress_class(:warning), do: "bg-amber-400"
  defp step_progress_class("failed"), do: "bg-red-500"
  defp step_progress_class("cancelled"), do: "bg-amber-300"
  defp step_progress_class("skipped"), do: "bg-stone-200"
  defp step_progress_class(_status), do: "bg-stone-200"

  defp step_count(steps, statuses), do: Enum.count(steps, &(&1.step_status in statuses))

  defp step_status_summary(run) do
    waiting =
      if run.active_steps == [], do: step_count(run.steps, ["queued", "scheduled"]), else: 0

    [
      {step_count(run.steps, ["executing"]),
       fn count -> gettext("%{count} running", count: count) end, "text-blue-500"},
      failure_summary(run),
      {waiting,
       fn count ->
         if run.status in ["queued", "running"],
           do: gettext("%{count} waiting", count: count),
           else: gettext("%{count} not run", count: count)
       end, "text-stone-400"},
      {step_count(run.steps, ["skipped"]),
       fn count -> gettext("%{count} skipped", count: count) end, "text-stone-400"},
      {step_count(run.steps, ["cancelled"]),
       fn count -> gettext("%{count} cancelled", count: count) end, "text-amber-600"}
    ]
    |> Enum.filter(fn {count, _label, _class} -> count > 0 end)
    |> Enum.map(fn {count, label, class} -> %{label: label.(count), class: class} end)
  end

  defp failure_summary(%{reason: :warnings} = run) do
    {step_count(run.steps, ["failed"]),
     fn count -> ngettext("1 optional failure", "%{count} optional failures", count) end,
     "text-amber-700"}
  end

  defp failure_summary(run) do
    {step_count(run.steps, ["failed"]), fn count -> gettext("%{count} failed", count: count) end,
     "font-medium text-red-500"}
  end

  attr(:id, :string, required: true)
  attr(:run_id, :string, required: true)
  attr(:step_id, :string, default: nil)
  attr(:message, :string, required: true)

  defp error_preview(assigns) do
    message = String.replace(assigns.message, ~r/\s+/, " ")

    preview =
      if String.length(message) > 110, do: String.slice(message, 0, 110) <> "…", else: message

    assigns = assign(assigns, :preview, preview)

    ~H"""
    <button
      id={@id}
      type="button"
      phx-click="show_errors"
      phx-value-run-id={@run_id}
      phx-value-step-id={@step_id}
      title={gettext("View error details")}
      class="block w-full cursor-pointer text-left text-xs text-red-600 hover:text-red-700"
    >
      <span class="line-clamp-2 break-words [overflow-wrap:anywhere]">{@preview}</span>
    </button>
    """
  end

  defp run_errors(run, full? \\ false) do
    errors =
      for step <- run.steps, is_binary(step.error) and step.error != "" do
        %{step_id: step.step_id, message: error_message(step, full?)}
      end

    message = error_message(run, full?)

    errors =
      if is_binary(message) and message != "" and not Enum.any?(errors, &(&1.message == message)) do
        errors ++ [%{step_id: nil, message: message}]
      else
        errors
      end

    Enum.sort_by(errors, &secondary_error?(&1.message))
  end

  defp error_message(error, true), do: Map.get(error, :error_detail) || error.error
  defp error_message(error, false), do: error.error

  defp secondary_error?(message) do
    String.starts_with?(message, [
      "blocked by dependency",
      "interrupted because flow run failed",
      "not executed because flow run failed"
    ])
  end

  defp time_window_from({%DateTime{} = from, %DateTime{}}) do
    from |> DateTime.to_unix() |> Integer.to_string()
  end

  defp time_window_from(_time_window), do: nil

  defp time_window_to({%DateTime{}, %DateTime{} = to}) do
    to |> DateTime.to_unix() |> Integer.to_string()
  end

  defp time_window_to(_time_window), do: nil

  defp time_window_label({%DateTime{} = from, %DateTime{} = to}) do
    "#{Calendar.strftime(from, "%d %b %H:%M")}–#{Calendar.strftime(to, "%H:%M UTC")}"
  end

  defp time_window_label(_time_window), do: "-"

  defp format_count(value) when is_integer(value), do: Integer.to_string(value)
  defp format_count(_value), do: "0"

  defp timing_total(%{run_duration_ms: run_duration_ms}) when is_integer(run_duration_ms) do
    "#{gettext("total")} #{format_duration(run_duration_ms)}"
  end

  defp timing_total(%{step_ready_total_ms: step_ready_total_ms})
       when is_integer(step_ready_total_ms) do
    "#{gettext("total")} #{format_duration(step_ready_total_ms)}"
  end

  defp timing_total(_run), do: "-"

  defp timing_breakdown(run) do
    [
      duration_part(gettext("deps"), run.step_dependency_wait_ms),
      duration_part(gettext("queue"), run.step_queue_wait_ms),
      duration_part(gettext("exec"), run.step_execution_ms)
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> "#{gettext("updated")} #{relative_time(run.updated_at)}"
      parts -> Enum.join(parts, " / ")
    end
  end

  defp duration_percent(ms, total) when is_integer(ms) and total > 0,
    do: Float.round(min(max(ms, 0) / total * 100, 100.0), 2)

  defp duration_percent(_ms, _total), do: 0.0

  attr(:run, :map, required: true)
  attr(:details, :boolean, default: false)

  defp run_timing(assigns) do
    assigns = assign(assigns, :timing, RunTiming.breakdown(assigns.run))

    ~H"""
    <div class="mt-1 min-w-0">
      <.timing_bar
        :if={@timing}
        timing={@timing}
        id={if @details, do: "panel-timing-#{@run.id}", else: "run-timing-#{@run.id}"}
        dependency_label={gettext("Dependencies / orchestration")}
      />
      <div class="flex flex-wrap items-baseline justify-between gap-x-3">
        <span :if={!@details} class="tabular-nums text-stone-600" title={timing_total(@run)}>
          {format_duration(@run.run_duration_ms)}
        </span>
        <.timing_legend
          :if={@details && @timing}
          timing={@timing}
          id={"run-timing-legend-#{@run.id}"}
          dependency_label={gettext("Dependencies / orchestration")}
        />
      </div>
    </div>
    """
  end

  attr(:timing, :map, required: true)
  attr(:id, :string, required: true)
  attr(:dependency_label, :string, default: nil)

  defp timing_bar(assigns) do
    phases = timing_phases(assigns.timing, assigns.dependency_label)
    segments = timing_segments(assigns.timing, phases)
    total = Enum.reduce(segments, 0, fn segment, sum -> sum + max(segment.ms || 0, 0) end)
    assigns = assign(assigns, segments: segments, total: total)

    ~H"""
    <div
      :if={@total > 0}
      id={@id}
      role="img"
      aria-label={timing_breakdown(@timing)}
      class="mb-2 flex h-1.5 overflow-hidden rounded-sm bg-stone-100"
    >
      <span
        :for={segment <- @segments}
        :if={is_integer(segment.ms) and segment.ms > 0}
        id={"#{@id}-#{segment.key}"}
        title={timing_segment_title(segment)}
        data-phase={segment.phase}
        data-from-ms={Map.get(segment, :from_ms)}
        data-to-ms={Map.get(segment, :to_ms)}
        class={["h-full min-w-0 border-r border-white/50 last:border-r-0", segment.class]}
        style={"width: #{duration_percent(segment.ms, @total)}%;"}
      ></span>
    </div>
    """
  end

  attr(:timing, :map, required: true)
  attr(:id, :string, required: true)
  attr(:dependency_label, :string, default: nil)

  defp timing_legend(assigns) do
    assigns = assign(assigns, :phases, timing_phases(assigns.timing, assigns.dependency_label))

    ~H"""
    <div id={@id} class="mt-1 flex flex-wrap gap-x-3 gap-y-1 text-[0.68rem] text-stone-500">
      <span
        :for={phase <- @phases}
        :if={is_integer(phase.ms)}
        data-phase={phase.key}
        title={phase.label}
        class="inline-flex items-center gap-1 whitespace-nowrap"
      >
        <span aria-hidden="true" class={["size-1.5 shrink-0 rounded-full", phase.class]}></span>
        {duration_part(phase.short_label, phase.ms)}
      </span>
    </div>
    """
  end

  defp timing_phases(timing, dependency_label) do
    [
      %{
        key: "deps",
        short_label: gettext("deps"),
        kind: :dependency,
        label: dependency_label || gettext("Dependencies"),
        ms: timing.step_dependency_wait_ms,
        class: "bg-stone-300"
      },
      %{
        key: "queue",
        short_label: gettext("queue"),
        kind: :queue,
        label: gettext("Queue"),
        ms: timing.step_queue_wait_ms,
        class: "bg-amber-400"
      },
      %{
        key: "exec",
        short_label: gettext("exec"),
        kind: :execution,
        label: gettext("Execution"),
        ms: timing.step_execution_ms,
        class: "bg-blue-400/80"
      }
    ]
  end

  defp timing_segments(%{segments: segments}, phases) do
    segments
    |> Enum.with_index()
    |> Enum.map(fn {segment, index} ->
      phase = Enum.find(phases, &(&1.kind == segment.kind))

      Map.merge(phase, %{
        key: "#{phase.key}-#{index}",
        phase: phase.key,
        ms: segment.to_ms - segment.from_ms,
        from_ms: segment.from_ms,
        to_ms: segment.to_ms,
        step_ids: segment.step_ids
      })
    end)
  end

  defp timing_segments(_timing, phases), do: Enum.map(phases, &Map.put(&1, :phase, &1.key))

  defp timing_segment_title(%{from_ms: from, to_ms: to, step_ids: steps} = segment) do
    range = "#{format_duration(from)}–#{format_duration(to)}"
    label = "#{segment.label}: #{format_duration(segment.ms)}"
    Enum.join([range, label] ++ steps, " · ")
  end

  defp timing_segment_title(segment), do: "#{segment.label}: #{format_duration(segment.ms)}"

  defp execution_label(metadata) when is_map(metadata) do
    executor = Map.get(metadata, "executor") || "-"
    runtime = execution_runtime(metadata)

    cond do
      is_binary(Map.get(runtime, "node_name")) ->
        "#{executor} / #{Map.get(runtime, "node_name")}"

      is_binary(Map.get(runtime, "pod_name")) ->
        "#{executor} / #{Map.get(runtime, "pod_name")}"

      true ->
        executor
    end
  end

  defp execution_label(_metadata), do: "-"

  # Keep fallback context on the label of the worker that took over.
  defp booster_sources(steps, execution) do
    cpu = cpu_source(encoding_booster_usage(steps), execution)
    gpu = %{icon: "hero-bolt", label: gettext("GPU booster")}

    case gpu_encoding_booster_usage(steps) do
      :used ->
        [gpu, cpu]

      :attempted ->
        [Map.put(gpu, :detail, gettext("Attempted")), cpu]

      {:fallback, reason} ->
        detail = gettext("GPU %{reason}", reason: String.replace(reason, "_", " "))
        title = gettext("GPU Booster → CPU Booster (%{reason})", reason: reason)
        [fallback_source(cpu || gpu, detail, title)]

      nil ->
        [cpu]
    end
    |> Enum.reject(&is_nil/1)
  end

  defp cpu_source(:used, _), do: %{icon: "hero-server", label: gettext("CPU booster")}

  defp cpu_source({:fallback, reason}, _) do
    %{
      icon: "hero-fire",
      label: "FLAME",
      detail: gettext("CPU %{reason}", reason: String.replace(reason, "_", " ")),
      title: gettext("Booster → FLAME (%{reason})", reason: reason)
    }
  end

  defp cpu_source(_, %{label: label}) when is_binary(label), do: nil

  defp cpu_source(:attempted, _),
    do: %{icon: "hero-server", label: gettext("CPU booster"), detail: gettext("Attempted")}

  defp cpu_source(:flame, _), do: %{icon: "hero-fire", label: "FLAME"}
  defp cpu_source(nil, _), do: nil

  defp fallback_source(source, detail, title) do
    Map.merge(source, %{
      detail: Enum.join(Enum.reject([detail, source[:detail]], &is_nil/1), " · "),
      title: Enum.join(Enum.reject([title, source[:title]], &is_nil/1), " · ")
    })
  end

  defp encoding_booster_usage(steps) when is_list(steps) do
    usages =
      steps
      |> Enum.map(&encoding_booster_step_usage(&1.step_type, &1.execution_metadata))
      |> Enum.reject(&is_nil/1)

    Enum.find(usages, &(&1 == :used)) ||
      Enum.find(usages, &match?({:fallback, _reason}, &1)) ||
      Enum.find(usages, &(&1 == :attempted)) ||
      Enum.find(usages, &(&1 == :flame))
  end

  defp encoding_booster_usage(_steps), do: nil

  defp encoding_booster_step_usage("media.transcode_h264_ladder", metadata)
       when is_map(metadata) do
    cond do
      Map.get(metadata, "encoding_booster_used") == true ->
        :used

      is_binary(Map.get(metadata, "encoding_booster_fallback")) ->
        {:fallback, Map.get(metadata, "encoding_booster_fallback")}

      Map.get(metadata, "encoding_booster_attempted") == true ->
        :attempted

      Map.get(metadata, "executor") == "flame" ->
        :flame

      true ->
        nil
    end
  end

  defp encoding_booster_step_usage("media.transcode_video", metadata) when is_map(metadata) do
    encoding_booster_step_usage("media.transcode_h264_ladder", metadata)
  end

  defp encoding_booster_step_usage(_step_type, _metadata), do: nil

  defp gpu_encoding_booster_usage(steps) when is_list(steps) do
    usages =
      steps
      |> Enum.map(&gpu_encoding_booster_step_usage(&1.step_type, &1.execution_metadata))
      |> Enum.reject(&is_nil/1)

    Enum.find(usages, &(&1 == :used)) ||
      Enum.find(usages, &match?({:fallback, _reason}, &1)) ||
      Enum.find(usages, &(&1 == :attempted))
  end

  defp gpu_encoding_booster_usage(_steps), do: nil

  defp gpu_encoding_booster_step_usage(step_type, metadata)
       when step_type in ["media.transcode_h264_ladder", "media.transcode_video"] and
              is_map(metadata) do
    cond do
      Map.get(metadata, "gpu_encoding_booster_used") == true ->
        :used

      is_binary(Map.get(metadata, "gpu_encoding_booster_fallback")) ->
        {:fallback, Map.get(metadata, "gpu_encoding_booster_fallback")}

      Map.get(metadata, "gpu_encoding_booster_attempted") == true ->
        :attempted

      true ->
        nil
    end
  end

  defp gpu_encoding_booster_step_usage(_step_type, _metadata), do: nil

  defp execution_detail(metadata) when is_map(metadata) do
    runtime = execution_runtime(metadata)

    [
      Map.get(runtime, "hardware_profile"),
      Map.get(runtime, "pod_name"),
      Map.get(runtime, "pod_ip"),
      flame_call_label(metadata),
      retry_policy_label(metadata)
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> case do
      [] -> "-"
      parts -> Enum.join(parts, " / ")
    end
  end

  defp execution_detail(_metadata), do: "-"

  defp execution_runtime(%{"runtime" => runtime}) when is_map(runtime), do: runtime
  defp execution_runtime(_metadata), do: %{}

  defp flame_call_label(%{"flame_call_ms" => ms}) when is_integer(ms) do
    "flame call #{format_duration(ms)}"
  end

  defp flame_call_label(_metadata), do: nil

  defp retry_policy_label(%{"retry_policy" => policy}) when is_map(policy) do
    attempts = Map.get(policy, "cycle_attempts")
    max_attempts = Map.get(policy, "max_execution_attempts")
    recoveries = Map.get(policy, "orphan_recoveries", 0)
    max_recoveries = Map.get(policy, "max_orphan_recoveries")

    cond do
      Map.get(policy, "exhausted") == true ->
        "automatic retry budget exhausted"

      is_integer(recoveries) and recoveries > 0 ->
        "cycle #{attempts}/#{max_attempts}, orphan recovery #{recoveries}/#{max_recoveries}"

      is_integer(attempts) and attempts > 1 ->
        "cycle #{attempts}/#{max_attempts}"

      true ->
        nil
    end
  end

  defp retry_policy_label(_metadata), do: nil

  defp ffmpeg_performance_label(%{"progress" => %{"source" => source} = progress})
       when source in ["ffmpeg", "encoding_booster"] do
    prefix = if source == "encoding_booster", do: "~", else: ""

    [
      performance_speed_part(progress),
      performance_fps_part(progress),
      performance_elapsed_part(progress)
    ]
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      parts -> prefix <> Enum.join(parts, " / ")
    end
  end

  defp ffmpeg_performance_label(_metadata), do: nil

  defp execution_progress_percent(%{"progress" => %{"percent" => percent}}, status)
       when status in ["executing", "running"] and is_number(percent) do
    percent
    |> max(0)
    |> min(100)
    |> round()
  end

  defp execution_progress_percent(_metadata, _status), do: nil

  defp execution_progress_label(metadata, mode \\ :full)

  defp execution_progress_label(%{"progress" => %{} = progress} = metadata, mode) do
    case execution_progress_percent(metadata, "executing") do
      nil ->
        nil

      percent ->
        prefix = if Map.get(progress, "source") == "encoding_booster", do: "~", else: ""
        suffix = if prefix == "~", do: gettext(" (estimated)"), else: ""

        case mode do
          :compact ->
            "#{prefix}#{percent}%"

          :full ->
            "#{prefix}#{percent}% #{execution_progress_stage(Map.get(progress, "stage"))}#{suffix}"
        end
    end
  end

  defp execution_progress_label(_metadata, _mode), do: nil

  defp execution_progress_stage("transcode"), do: gettext("encoding")
  defp execution_progress_stage("package_hls"), do: gettext("packaging")
  defp execution_progress_stage("extract_frame"), do: gettext("extracting")
  defp execution_progress_stage("generate_segments"), do: gettext("generating")
  defp execution_progress_stage("generate_storyboard"), do: gettext("generating")
  defp execution_progress_stage(_stage), do: gettext("processing")

  defp performance_speed_part(%{"speed_x" => speed_x}) when is_number(speed_x) do
    "#{format_speed(speed_x)} realtime"
  end

  defp performance_speed_part(_progress), do: nil

  defp performance_fps_part(%{"fps" => fps}) when is_number(fps), do: format_fps(fps)
  defp performance_fps_part(_progress), do: nil

  defp performance_elapsed_part(%{"ffmpeg_elapsed_ms" => ms}) when is_integer(ms) do
    "#{format_duration(ms)} FFmpeg"
  end

  defp performance_elapsed_part(_progress), do: nil

  defp format_fps(value) when is_number(value) do
    value = Float.round(value * 1.0, 1)

    if value == trunc(value), do: "#{trunc(value)} fps", else: "#{value} fps"
  end

  defp duration_part(_label, nil), do: nil
  defp duration_part(label, ms) when is_integer(ms), do: "#{label} #{format_duration(ms)}"

  defp relative_time(%DateTime{} = datetime) do
    seconds = DateTime.diff(DateTime.utc_now(), datetime, :second)

    cond do
      seconds < 60 -> gettext("now")
      seconds < 3600 -> "#{div(seconds, 60)}m"
      seconds < 86_400 -> "#{div(seconds, 3600)}h"
      true -> "#{div(seconds, 86_400)}d"
    end
  end

  defp relative_time(_datetime), do: "-"

  defp open_action(%{video_deleted?: true}), do: nil

  defp open_action(run) do
    case Application.get_env(:mave_core, :flow_runs_open_action) do
      {module, function} when is_atom(module) and is_atom(function) ->
        with true <- Code.ensure_loaded?(module),
             true <- function_exported?(module, function, 1) do
          apply(module, function, [run])
        else
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp inspection_actions_for(run, step \\ nil) do
    case Application.get_env(:mave_core, :flow_runs_inspection_actions) do
      {module, function} when is_atom(module) and is_atom(function) ->
        with true <- Code.ensure_loaded?(module),
             true <- function_exported?(module, function, 1),
             actions when is_list(actions) <- apply(module, function, [%{run: run, step: step}]) do
          Enum.filter(actions, &valid_inspection_action?/1)
        else
          _ -> []
        end

      _ ->
        []
    end
  end

  defp valid_inspection_action?(%{to: to}) when is_binary(to), do: true
  defp valid_inspection_action?(_action), do: false
end
