defmodule MaveCoreWeb.Live.Dashboard.Flow.RunsTest do
  use MaveCoreWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MaveCore.Accounts
  alias MaveCore.Embeds
  alias MaveCore.Embeds.Embed
  alias MaveCore.Flow
  alias MaveCore.Flow.Run
  alias MaveCore.Flow.StepRun
  alias MaveCore.Repo
  alias MaveCore.Spaces.Domain
  alias MaveCore.Spaces.Space

  @definition %{
    "steps" => [
      %{"id" => "source", "type" => "source.resolve", "name" => "Resolve Source"},
      %{
        "id" => "manifest",
        "type" => "manifest.build",
        "name" => "Build Manifest",
        "depends_on" => ["source"]
      }
    ]
  }

  setup do
    old_flow_admin_config = Application.get_env(:mave_core, :flow_admin)
    old_inspection_actions = Application.get_env(:mave_core, :flow_runs_inspection_actions)
    old_sections = Application.get_env(:mave_core, :extra_flow_run_sections)

    Application.put_env(:mave_core, :flow_admin, emails: [], email_domains: ["mave.io"])

    on_exit(fn ->
      restore_env(:flow_admin, old_flow_admin_config)
      restore_env(:flow_runs_inspection_actions, old_inspection_actions)
      restore_env(:extra_flow_run_sections, old_sections)
    end)
  end

  test "/flow/runs is only available to flow admins", %{conn: conn} do
    {_user, conn} = authenticated_conn(conn, "runs-customer@example.com")
    Application.put_env(:mave_core, :extra_flow_run_sections, [%{id: "pool", module: __MODULE__}])

    assert {:error, {:live_redirect, %{to: to}}} =
             live(conn, "/flow/runs?run=#{MaveCore.LegacyShortUUID.generate()}")

    assert String.ends_with?(to, "/videos")
  end

  test "run rows show a stable UTC start time and the worker without opening the steps", %{
    conn: conn
  } do
    {admin, conn} = authenticated_conn(conn, "runs-execution@mave.io")
    run = create_succeeded_run!(admin.current_space_membership.space.hash, "CustomPool")
    put_booster_execution!(run.id, %{"executor" => "worker", "encoding_booster_used" => false})
    Application.put_env(:mave_core, :extra_flow_run_sections, [%{id: "pool", module: __MODULE__}])

    {:ok, view, _} = live(conn, "/flow/runs")
    selector = "#run-row-#{run.id}"

    assert has_element?(
             view,
             selector <> " time[datetime='#{DateTime.to_iso8601(run.started_at)}']",
             Calendar.strftime(run.started_at, "%d %b %Y")
           )

    assert has_element?(
             view,
             selector <> " time",
             Calendar.strftime(run.started_at, "%H:%M:%S UTC")
           )

    assert has_element?(view, selector, "Render pool")
    assert has_element?(view, selector, "worker-1")
    refute has_element?(view, selector, "Booster not used")
    refute has_element?(view, "#run-steps-#{run.id}")
    view |> element("#toggle-run-#{run.id}") |> render_click()
    assert has_element?(view, "#run-details #run-step-#{run.id}-manifest", "worker-1")
    refute has_element?(view, "#flow-runs-table #run-steps-#{run.id}")
    refute has_element?(view, "#run-step-#{run.id}-manifest", "Booster not used")
    refute has_element?(view, "#run-step-#{run.id}-source", "Render pool")
    view |> element("#close-run") |> render_click()
    refute has_element?(view, "#run-details")
  end

  def executions(%{runs: runs}) do
    for run <- runs,
        run.embed_hash == "CustomPool",
        key <- [run.id, {run.id, "manifest"}],
        into: %{} do
      {key, %{label: "Render pool", detail: "worker-1"}}
    end
  end

  test "the row opens a compact view and can switch between all steps and the longest work", %{
    conn: conn
  } do
    {admin, conn} = authenticated_conn(conn, "runs-details@mave.io")
    space = admin.current_space_membership.space
    run = create_succeeded_run!(space.hash, "LongRun")
    other = create_succeeded_run!(space.hash, "SecondRun")

    for index <- 1..6 do
      start = DateTime.add(run.started_at, 60, :second)

      Repo.insert!(%StepRun{
        flow_run_id: run.id,
        step_id: "frame_#{index}",
        step_type: "media.extract_frame",
        status: "succeeded",
        inserted_at: run.started_at,
        scheduled_at: start,
        started_at: start,
        completed_at: DateTime.add(start, index, :second)
      })
    end

    {:ok, view, _} = live(conn, "/flow/runs")
    row = "#run-row-#{run.id}"
    refute has_element?(view, row <> " .hero-chevron-right")
    view |> element(row) |> render_click()
    assert has_element?(view, "#toggle-run-#{run.id}[aria-expanded=true]")
    assert has_element?(view, "#run-steps-#{run.id}", "Longest steps")
    assert has_element?(view, "#run-step-#{run.id}-manifest details:not([open]) > summary", "4m")
    assert has_element?(view, "#run-step-#{run.id}-frame_6 summary", "6s")
    refute has_element?(view, "#run-step-#{run.id}-frame_1")

    assert has_element?(
             view,
             "#run-step-#{run.id}-frame_6 [data-from-ms='60000'][data-to-ms='66000']"
           )

    view |> element("#toggle-all-steps-#{run.id}") |> render_click()
    assert has_element?(view, "#run-step-#{run.id}-frame_1 summary", "1s")
    assert has_element?(view, "#run-step-#{run.id}-frame_1 details #retry-step-#{run.id}-frame_1")
    view |> element("#run-row-#{other.id}") |> render_click()
    assert has_element?(view, "#run-steps-#{other.id}")
    view |> element(row) |> render_click()
    refute has_element?(view, "#run-step-#{run.id}-frame_1")
    view |> element(row) |> render_click()
    refute has_element?(view, "#run-details")
  end

  test "closing an unusable source keeps the error in resolved history", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "resolution-admin@mave.io")
    space = admin.current_space_membership.space
    run = create_failed_run!(space.hash, "badsource1")
    {:ok, view, _html} = live(conn, "/flow/runs?status=failed")
    view |> element("#run-errors-#{run.id} button") |> render_click()
    assert has_element?(view, "#close-unusable-source[data-confirm]")
    view |> element("#close-unusable-source") |> render_click()
    refute has_element?(view, "#run-row-#{run.id}")
    assert Repo.get!(Run, run.id).status == "failed"

    view |> element("a[href='/flow/runs?status=resolved']") |> render_click()
    assert has_element?(view, "#run-row-#{run.id}", "Source unusable")
    view |> element("#run-errors-#{run.id} button") |> render_click()
    assert has_element?(view, "#error-detail-0", "ffmpeg exited 1")
    refute has_element?(view, "#close-unusable-source")
  end

  test "issue filters separate blocked publication, inactivity and optional errors", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-issues@mave.io")
    space = admin.current_space_membership.space
    blocked = create_failed_run!(space.hash, "BlockedUpload")
    stalled = create_succeeded_run!(space.hash, "StalledUpload")
    warning = create_succeeded_run!(space.hash, "OptionalError")
    old = DateTime.add(DateTime.utc_now(), -31, :minute)
    stalled |> Run.changeset(%{status: "running", completed_at: nil}) |> Repo.update!()

    update_step_run!(stalled.id, "manifest", %{
      status: "executing",
      started_at: old,
      completed_at: nil
    })

    import Ecto.Query

    Repo.update_all(from(r in Run, where: r.id == ^stalled.id),
      set: [updated_at: old, inserted_at: old, started_at: old]
    )

    Repo.update_all(from(s in StepRun, where: s.flow_run_id == ^stalled.id),
      set: [updated_at: old, scheduled_at: old, inserted_at: old]
    )

    Repo.insert!(%StepRun{
      flow_run_id: warning.id,
      step_id: "notes",
      step_type: "ai.describe_video",
      status: "failed",
      error: "No notes"
    })

    {:ok, view, _} = live(conn, "/flow/runs")

    assert has_element?(
             view,
             "#filter-issue option[value=all][selected][disabled]",
             "Filter by issue"
           )

    refute has_element?(view, "#clear-issue-filter")
    assert has_element?(view, "#run-row-#{warning.id}", "Warnings")
    assert has_element?(view, "#step-summary-#{warning.id}", "1 optional")
    assert has_element?(view, "#step-progress-#{warning.id}-notes.bg-amber-400")
    refute has_element?(view, "#run-errors-#{warning.id}")
    view |> element("#run-issue-filter") |> render_change(%{"issue" => "blocked"})
    assert_patch(view, "/flow/runs?status=blocked")
    assert has_element?(view, "#filter-issue option[value=blocked][selected]")

    assert has_element?(
             view,
             "#filter-issue option[value=all]:not([disabled])",
             "Clear issue filter"
           )

    assert has_element?(view, "#run-row-#{blocked.id}")
    refute has_element?(view, "#run-row-#{warning.id}")
    refute has_element?(view, "#run-row-#{stalled.id}")
    render_patch(view, "/flow/runs?status=stalled")
    assert has_element?(view, "#run-row-#{stalled.id}")
    refute has_element?(view, "#run-row-#{blocked.id}")
    render_patch(view, "/flow/runs?status=warnings")
    assert has_element?(view, "#run-row-#{warning.id}")
    refute has_element?(view, "#run-row-#{blocked.id}")
    refute has_element?(view, "#run-row-#{stalled.id}")
    view |> element("#clear-issue-filter") |> render_click()
    assert_patch(view, "/flow/runs")
    assert has_element?(view, "#filter-issue option[value=all][selected]", "Filter by issue")
    assert has_element?(view, "#run-row-#{blocked.id}")
    assert has_element?(view, "#run-row-#{stalled.id}")
    assert has_element?(view, "#run-row-#{warning.id}")
  end

  test "an empty issue filter is explicit and can be cleared from the dropdown", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-empty-filter@mave.io")
    success = create_succeeded_run!(admin.current_space_membership.space.hash, "NoProblems")
    {:ok, view, _} = live(conn, "/flow/runs?status=blocked")
    assert render(view) =~ "No blocked videos in this selection."
    refute has_element?(view, "#run-row-#{success.id}")
    view |> form("#run-issue-filter", issue: "all") |> render_change()
    assert_patch(view, "/flow/runs")
    assert has_element?(view, "#run-row-#{success.id}")
    refute has_element?(view, "#clear-issue-filter")
  end

  test "a later successful run removes an old failure from the open failure filter in realtime",
       %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "later-admin@mave.io")
    space = admin.current_space_membership.space
    failed = create_failed_run!(space.hash, "retried001")
    {:ok, view, _html} = live(conn, "/flow/runs?status=failed")
    assert has_element?(view, "#run-row-#{failed.id}")

    success = create_succeeded_run!(space.hash, "retried001")
    send(view.pid, {:flow_run_updated, %{"flow_run_id" => success.id, "status" => "succeeded"}})
    refute has_element?(view, "#run-row-#{failed.id}")
    view |> element("a[href='/flow/runs?status=resolved']") |> render_click()
    assert has_element?(view, "#run-row-#{failed.id}", "Later succeeded")
    refute has_element?(view, "#recover-run-#{failed.id}")
  end

  test "run history marks deleted videos and preserves status when filtering", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "history-admin@mave.io")
    space = admin.current_space_membership.space
    {:ok, existing} = Embeds.create_video_embed(space, %{"name" => "Existing"})
    {:ok, deleted} = Embeds.create_video_embed(space, %{"name" => "Deleted"})
    existing_run = create_failed_run!(space.hash, existing.hash)
    deleted_run = create_failed_run!(space.hash, deleted.hash)
    deleted |> Ecto.Changeset.change(deleted_at: DateTime.utc_now()) |> Repo.update!()

    {:ok, view, _html} = live(conn, "/flow/runs?status=failed")
    assert has_element?(view, "#run-row-#{existing_run.id}")
    assert has_element?(view, "#step-summary-#{existing_run.id}", "1/2 done")
    assert has_element?(view, "#step-summary-#{existing_run.id}", "1 failed")
    assert has_element?(view, "#run-errors-#{existing_run.id}", "manifest")
    assert has_element?(view, "#run-errors-#{existing_run.id}", "ffmpeg exited 1")
    refute has_element?(view, "#run-row-#{existing_run.id}", "Existing")
    refute has_element?(view, "#run-row-#{deleted_run.id}")
    assert has_element?(view, "#video-filter-existing[aria-current=true]", "Not deleted")
    view |> element("#video-filter-all") |> render_click()
    assert_patch(view, "/flow/runs?status=failed&video_status=all")
    assert has_element?(view, "#run-row-#{deleted_run.id}")
    assert has_element?(view, "#deleted-video-#{deleted_run.id}", "Video deleted")
    refute has_element?(view, "#recover-run-#{deleted_run.id}")

    view |> element("#toggle-run-#{deleted_run.id}") |> render_click()
    refute has_element?(view, "#retry-step-#{deleted_run.id}-manifest")
    render_click(view, "retry_step", %{"run-id" => deleted_run.id, "step-id" => "manifest"})
    assert has_element?(view, "#flash-error", "This video has been deleted.")
    assert Repo.get!(Run, deleted_run.id).status == "failed"

    view |> element("#video-filter-deleted") |> render_click()
    assert_patch(view, "/flow/runs?status=failed&video_status=deleted")
    refute has_element?(view, "#run-row-#{existing_run.id}")
    assert has_element?(view, "#run-row-#{deleted_run.id}")
    assert has_element?(view, "#video-filter-deleted[aria-current=true]")

    view |> element("#video-filter-existing") |> render_click()
    assert_patch(view, "/flow/runs?status=failed")
    assert has_element?(view, "#run-row-#{existing_run.id}")
    refute has_element?(view, "#run-row-#{deleted_run.id}")

    view |> element("#video-filter-all") |> render_click()
    assert_patch(view, "/flow/runs?status=failed&video_status=all")
    assert has_element?(view, "#run-row-#{deleted_run.id}")
  end

  test "run history keeps multiple errors compact and opens their details", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "step-errors@mave.io")
    run = create_failed_run!(admin.current_space_membership.space.hash, "StepErrors")

    update_step_run!(run.id, "source", %{status: "failed", error: "source transfer failed"})
    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#step-summary-#{run.id}", "2 failed")

    assert has_element?(
             view,
             "#step-progress-#{run.id}-source[data-status=failed][title='source: failed']"
           )

    assert has_element?(view, "#step-progress-#{run.id}-manifest[data-status=failed]")
    assert has_element?(view, "#run-errors-#{run.id}", "source transfer failed")
    refute has_element?(view, "#run-errors-#{run.id}", "ffmpeg exited 1")
    assert has_element?(view, "#more-errors-#{run.id}", "+1 more")
    refute has_element?(view, "#run-steps-#{run.id}")
    view |> element("#more-errors-#{run.id}") |> render_click()
    assert has_element?(view, "#error-detail-0", "source transfer failed")
    assert has_element?(view, "#error-detail-1", "ffmpeg exited 1")
    view |> element("#close-error-details") |> render_click()
    refute has_element?(view, "#run-error-details")
  end

  test "error details preserve stored text beyond the preview and escape markup", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "error-details@mave.io")
    run = create_failed_run!(admin.current_space_membership.space.hash, "ErrorDetails")

    message =
      String.pad_trailing("media command timed out\n", 230, "x") <> "\nTAIL <script>x</script>"

    update_step_run!(run.id, "manifest", %{error: message})
    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#show-errors-#{run.id}", "media command timed out")
    refute has_element?(view, "#run-row-#{run.id}", "TAIL")
    refute has_element?(view, "#run-error-details")

    view |> element("#show-errors-#{run.id}") |> render_click()
    assert has_element?(view, "#error-detail-0", "TAIL <script>x</script>")
    assert has_element?(view, "#run-error-details button[aria-label='Copy to clipboard']")
    refute has_element?(view, "#run-error-details script")
    view |> element("#close-error-details") |> render_click()

    view |> element("#toggle-run-#{run.id}") |> render_click()
    view |> element("#show-step-error-#{run.id}-manifest") |> render_click()
    assert has_element?(view, "#error-detail-0", "TAIL <script>x</script>")
    refute has_element?(view, "#error-detail-1")
  end

  test "a blocked dependency does not hide the original error", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "error-priority@mave.io")
    run = create_failed_run!(admin.current_space_membership.space.hash, "ErrorPriority")

    update_step_run!(run.id, "source", %{
      status: "failed",
      error: "blocked by dependency manifest"
    })

    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#run-errors-#{run.id}", "ffmpeg exited 1")
    refute has_element?(view, "#run-errors-#{run.id}", "blocked by dependency")
    render_click(view, "show_errors", %{"run-id" => Ecto.UUID.generate()})
    refute has_element?(view, "#run-error-details")
    view |> element("#show-errors-#{run.id}") |> render_click()
    assert has_element?(view, "#error-detail-0", "ffmpeg exited 1")
    assert has_element?(view, "#error-detail-1", "blocked by dependency manifest")
  end

  test "step overview distinguishes skipped steps from work that did not run", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "step-summary@mave.io")
    run = create_failed_run!(admin.current_space_membership.space.hash, "StepSummary")
    update_step_run!(run.id, "source", %{status: "skipped"})
    update_step_run!(run.id, "manifest", %{status: "queued", error: nil})

    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#step-summary-#{run.id}", "1 skipped")
    assert has_element?(view, "#step-summary-#{run.id}", "1 not run")
    refute has_element?(view, "#step-summary-#{run.id}", "waiting")
    assert has_element?(view, "#step-progress-#{run.id}-source[data-status=skipped]")
    assert has_element?(view, "#step-progress-#{run.id}-manifest[data-status=queued]")
    view |> element("#step-summary-#{run.id}") |> render_click()
    assert has_element?(view, "#run-steps-#{run.id}")
  end

  test "run timing shows the time split without counting parallel execution twice in chronological order",
       %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "timing-bars@mave.io")
    space = admin.current_space_membership.space
    run = create_succeeded_run!(space.hash, "RunTiming")
    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#run-row-#{run.id} #run-timing-#{run.id}")
    refute has_element?(view, "#run-timing-legend-#{run.id}")
    view |> element("#toggle-run-#{run.id}") |> render_click()

    assert has_element?(
             view,
             "#run-timing-legend-#{run.id} [data-phase=deps][title='Dependencies / orchestration']",
             "deps 2m 40s"
           )

    assert has_element?(
             view,
             "#run-timing-legend-#{run.id} [data-phase=queue][title=Queue]",
             "queue 3m 10s"
           )

    assert has_element?(
             view,
             "#run-timing-legend-#{run.id} [data-phase=exec][title=Execution]",
             "exec 4m 10s"
           )

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(1)[data-phase=deps][data-from-ms='0'][data-to-ms='30000']"
           )

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(2)[data-phase=queue][data-from-ms='30000'][data-to-ms='40000']"
           )

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(3)[data-phase=exec][data-from-ms='40000'][data-to-ms='50000']"
           )

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(4)[data-phase=deps][data-from-ms='50000'][data-to-ms='180000']"
           )

    assert has_element?(view, "#run-timing-#{run.id} > span:nth-child(5)[data-phase=queue]")

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(6)[data-phase=exec][title='6m–10m · Execution: 4m · manifest']"
           )

    update_step_run!(run.id, "source", %{
      scheduled_at: run.started_at,
      started_at: run.started_at,
      completed_at: run.completed_at
    })

    Flow.Events.broadcast_updated(run.id, %{})
    render(view)

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(1)[data-phase=exec][style='width: 60.0%;']"
           )

    assert has_element?(
             view,
             "#run-timing-#{run.id} > span:nth-child(2)[data-phase=exec][style='width: 40.0%;']"
           )

    refute has_element?(view, "#run-timing-#{run.id} [data-phase=queue]")
    refute has_element?(view, "#run-timing-#{run.id} [data-phase=deps]")
  end

  test "performance separates slow work from time spent waiting and leaves history visible", %{
    conn: conn
  } do
    {admin, conn} = authenticated_conn(conn, "runs-calm-admin@mave.io")

    run =
      create_succeeded_run!(admin.current_space_membership.space.hash, "CalmHistory",
        seconds: [manifest: 301, dependency: 120, queue: 180]
      )

    {:ok, view, _html} = live(conn, "/flow/runs")

    assert has_element?(view, "#run-row-#{run.id}")
    assert has_element?(view, "#flow-performance", "Last 24h")
    assert has_element?(view, "#slowest-step", "10s")
    assert has_element?(view, "#longest-queue", "3m")
    refute has_element?(view, "#flow-performance-panel")

    view |> element("#longest-queue") |> render_click()
    assert has_element?(view, "#metric-queue[aria-pressed=true]")
    assert has_element?(view, "#step-ranking a:first-child#inspect-step-manifest-build", "3m")

    view |> element("#metric-execution") |> render_click()
    assert has_element?(view, "#step-ranking a:first-child#inspect-step-source-resolve", "10s")
    assert has_element?(view, "#inspect-step-manifest-build", "1s")
    view |> element("#metric-dependencies") |> render_click()
    assert has_element?(view, "#inspect-step-manifest-build", "2m")
    view |> element("#metric-total") |> render_click()
    assert has_element?(view, "#inspect-step-manifest-build", "5m 1s")
    render_click(view, "show_performance", %{"metric" => "unknown"})
    assert has_element?(view, "#metric-total[aria-pressed=true]")

    view |> element("#close-performance") |> render_click()
    refute has_element?(view, "#flow-performance-panel")
    assert has_element?(view, "#run-row-#{run.id}")
  end

  test "the performance overview handles an empty period", %{conn: conn} do
    {_admin, conn} = authenticated_conn(conn, "empty-history@mave.io")
    {:ok, view, _} = live(conn, "/flow/runs")
    assert has_element?(view, "#slowest-step", "—")
    view |> element("#show-step-times") |> render_click()
    assert has_element?(view, "#flow-performance-panel", "No completed steps")
    view |> element("#performance-encoding") |> render_click()
    assert has_element?(view, "#encoding-performance", "No completed encodes")
  end

  test "/flow/runs renders durable dependency, queue, execution, and total timing data", %{
    conn: conn
  } do
    {admin, conn} = authenticated_conn(conn, "runs-admin@mave.io")
    space = admin.current_space_membership.space

    Application.put_env(
      :mave_core,
      :flow_runs_inspection_actions,
      {__MODULE__, :flow_runs_inspection_actions}
    )

    run = create_failed_run!(space.hash, "FailedRuntime")

    {:ok, view, html} = live(conn, "/flow/runs")

    assert html =~ "Runs"
    assert html =~ "Duration"
    assert html =~ "Performance"
    refute has_element?(view, "#flow-performance-panel")
    assert has_element?(view, "#flow-performance", "Avg run time")
    assert has_element?(view, "#longest-queue", "3m")
    assert has_element?(view, "#slowest-step", "4m")
    html = view |> element("#show-step-times") |> render_click()
    assert has_element?(view, "#metric-execution[aria-pressed=true]")
    assert html =~ "inspect-step-manifest-build"
    assert html =~ "FailedRuntime"
    assert has_element?(view, "#step-summary-#{run.id}", "/2 done")
    assert html =~ "total 10m"
    assert has_element?(view, "#flow-runs-scroll[phx-hook='preserve_scroll']")
    assert has_element?(view, "#flow-runs-table[role='table']")
    assert has_element?(view, "#toggle-run-#{run.id}")

    html =
      view
      |> element("#inspect-step-manifest-build")
      |> render_click()

    refute has_element?(view, "#flow-performance-panel")
    assert html =~ "manifest.build"
    assert html =~ "Clear"
    assert html =~ "FailedRuntime"

    html = render_click(view, "toggle_steps", %{"run-id" => run.id})

    assert html =~ "source.resolve"
    assert html =~ "manifest.build"
    assert html =~ "Executor"
    assert html =~ "flame / compute-node-1"
    assert html =~ "inline / api-node-1"
    assert html =~ "flame-runner-a"
    assert html =~ "flame call 4m"
    assert html =~ "Metrics run"
    assert html =~ "https://grafana.example/runs/#{run.id}"
    assert html =~ "Metrics manifest"
    assert html =~ "https://grafana.example/steps/manifest"
    assert html =~ "attempt 1"
    assert has_element?(view, "#step-timing-#{run.id}-manifest-deps[title='Dependencies: 2m']")
    assert has_element?(view, "#step-timing-#{run.id}-manifest-queue[title='Queue: 3m']")
    assert has_element?(view, "#step-timing-#{run.id}-manifest-exec[title='Execution: 4m']")
    assert has_element?(view, "#step-summary-#{run.id}", "/2 done")
  end

  test "/flow/runs renders timing data for succeeded runs", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-succeeded-admin@mave.io")
    space = admin.current_space_membership.space

    run = create_succeeded_run!(space.hash, "SucceededRuntime")

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded")

    assert html =~ "SucceededRuntime"
    refute has_element?(view, "#run-row-#{run.id}", "manifest.build")
    assert has_element?(view, "#step-summary-#{run.id}", "/2 done")
    assert html =~ "total 10m"

    html = render_click(view, "toggle_steps", %{"run-id" => run.id})

    assert html =~ "source.resolve"
    assert html =~ "manifest.build"
    assert html =~ "succeeded"
    assert html =~ "retry-step-#{run.id}-manifest"
    assert has_element?(view, "#step-summary-#{run.id}", "/2 done")

    html =
      view
      |> element("#retry-step-#{run.id}-manifest")
      |> render_click()

    assert html =~ "Flow step retried"
  end

  test "/flow/runs labels published runs that continue background work", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-playable-admin@mave.io")
    space = admin.current_space_membership.space

    definition = %{
      "steps" =>
        @definition["steps"] ++
          [
            %{
              "id" => "background",
              "type" => "event.notify_webhook",
              "name" => "Background work",
              "depends_on" => ["manifest"],
              "lane" => "background",
              "required" => false
            }
          ]
    }

    {:ok, template} =
      Flow.create_template(%{"slug" => unique_hash("playable"), "name" => "Playable"})

    {:ok, _version} = Flow.create_version(template.id, %{"definition" => definition})

    ensure_run_embed!(space.hash, "PlayableBackground")

    {:ok, run} =
      Flow.start_run(
        template.slug,
        %{"space_hash" => space.hash, "embed_hash" => "PlayableBackground"},
        enqueue: false
      )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    for step_id <- ["source", "manifest"] do
      StepRun
      |> Repo.get_by!(flow_run_id: run.id, step_id: step_id)
      |> StepRun.changeset(%{status: "succeeded", started_at: now, completed_at: now})
      |> Repo.update!()
    end

    {:ok, _view, html} = live(conn, "/flow/runs?status=running")

    assert html =~ "awaiting work"
    assert html =~ "playable/background"
    assert html =~ "playable · background work"
  end

  test "/flow/runs displays the public embed id for current embeds", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-public-id-admin@mave.io")
    space = admin.current_space_membership.space
    assert {:ok, embed} = Embeds.create_video_embed(space, %{"name" => "Public ID"})

    _run = create_failed_run!(space.hash, embed.hash)

    {:ok, _view, html} = live(conn, "/flow/runs?status=failed")

    assert html =~ "#{space.hash}#{embed.hash}"
  end

  test "/flow/runs renders encoding performance by executor and workload", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-ffmpeg-admin@mave.io")
    space = admin.current_space_membership.space

    run = create_succeeded_run!(space.hash, "FfmpegRuntime")
    put_ffmpeg_performance!(run.id)

    {:ok, view, _html} = live(conn, "/flow/runs?status=succeeded")

    html = view |> element("#show-encoding-performance") |> render_click()
    assert has_element?(view, "#encoding-performance")
    assert html =~ "scaleway-gp1-s"
    assert html =~ "Median speed"
    assert html =~ "Median FFmpeg"
    assert html =~ "Median step"
    assert html =~ "P95 step"
    assert html =~ "FLAME"
    assert html =~ "2.4×"
    assert html =~ "sd, hd"
    assert html =~ "preset veryfast"

    html = render_click(view, "toggle_steps", %{"run-id" => run.id})

    assert html =~ "scaleway-gp1-s / flame-runner-b"
    assert html =~ "2.4× realtime / 72.5 fps / 24s FFmpeg"
  end

  test "encoding performance labels remote CPU work without inventing hardware", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-remote-performance@mave.io")
    run = create_succeeded_run!(admin.current_space_membership.space.hash, "RemotePerformance")
    step = put_ffmpeg_performance!(run.id)

    metadata =
      step.execution_metadata
      |> Map.put("executor", "encoding_booster")
      |> Map.put("runtime", %{"hardware_profile" => "dispatch-worker-hardware"})

    step |> StepRun.changeset(%{execution_metadata: metadata}) |> Repo.update!()
    {:ok, view, _html} = live(conn, "/flow/runs")
    view |> element("#show-encoding-performance") |> render_click()
    assert has_element?(view, "#encoding-performance", "CPU booster")
    assert has_element?(view, "#encoding-performance", "Hardware not reported")
    refute has_element?(view, "#encoding-performance", "dispatch-worker-hardware")
    refute has_element?(view, "#encoding-performance", "unlabeled")
  end

  test "/flow/runs shows whether ladder steps used the encoding booster", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-booster-admin@mave.io")
    space = admin.current_space_membership.space

    used_run = create_succeeded_run!(space.hash, "BoosterUsedRuntime")

    put_booster_execution!(used_run.id, %{
      "executor" => "encoding_booster",
      "encoding_booster_attempted" => true,
      "encoding_booster_used" => true,
      "progress" => %{
        "source" => "encoding_booster",
        "status" => "executing",
        "stage" => "transcode",
        "percent" => 42.0,
        "speed_x" => 2.4,
        "ffmpeg_elapsed_ms" => 24_800
      }
    })

    fallback_run = create_succeeded_run!(space.hash, "BoosterFallbackRuntime")

    put_booster_execution!(fallback_run.id, %{
      "executor" => "flame",
      "encoding_booster_attempted" => true,
      "encoding_booster_used" => false,
      "encoding_booster_fallback" => "busy"
    })

    unused_run = create_succeeded_run!(space.hash, "BoosterUnusedRuntime")

    put_booster_execution!(unused_run.id, %{
      "executor" => "flame",
      "encoding_booster_attempted" => false,
      "encoding_booster_used" => false
    })

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded")

    assert html =~ "CPU booster"
    assert has_element?(view, "#run-row-#{used_run.id} .hero-server")
    assert html =~ "Booster → FLAME (busy)"
    assert has_element?(view, "#run-row-#{fallback_run.id} .hero-fire")
    assert has_element?(view, "#run-row-#{fallback_run.id}", "CPU busy")
    refute html =~ "Booster not used"
    assert has_element?(view, "#run-row-#{unused_run.id}", "FLAME")
    refute html =~ "~42% encoding (estimated)"

    html = render_click(view, "toggle_steps", %{"run-id" => used_run.id})
    assert html =~ "CPU booster"
    assert html =~ "~2.4× realtime / 24s FFmpeg"
  end

  test "/flow/runs identifies GPU booster use and CPU fallback", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-gpu-booster-admin@mave.io")
    space = admin.current_space_membership.space

    used_run = create_succeeded_run!(space.hash, "GpuBoosterUsedRuntime")

    put_booster_execution!(used_run.id, %{
      "executor" => "gpu_encoding_booster",
      "gpu_encoding_booster_attempted" => true,
      "gpu_encoding_booster_used" => true
    })

    fallback_run = create_succeeded_run!(space.hash, "GpuBoosterFallbackRuntime")

    put_booster_execution!(fallback_run.id, %{
      "executor" => "encoding_booster",
      "gpu_encoding_booster_attempted" => true,
      "gpu_encoding_booster_used" => false,
      "gpu_encoding_booster_fallback" => "busy",
      "encoding_booster_attempted" => true,
      "encoding_booster_used" => true
    })

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded")

    assert has_element?(view, "#run-row-#{used_run.id}", "GPU booster")
    assert has_element?(view, "#run-row-#{used_run.id} .hero-bolt")
    assert has_element?(view, "#run-row-#{fallback_run.id} .hero-server")
    assert has_element?(view, "#run-row-#{fallback_run.id}", "GPU busy")
    refute has_element?(view, "#run-row-#{fallback_run.id} .hero-bolt")
    assert html =~ "GPU Booster → CPU Booster (busy)"
  end

  test "/flow/runs can recover a failed run", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-recover-admin@mave.io")
    space = admin.current_space_membership.space

    run = create_failed_run!(space.hash, "RecoverRuntime")

    {:ok, view, html} = live(conn, "/flow/runs")

    assert html =~ "RecoverRuntime"
    assert html =~ "recover-run-#{run.id}"

    html =
      view
      |> element("#recover-run-#{run.id}")
      |> render_click()

    assert html =~ "Flow recovery started"
  end

  test "/flow/runs applies live updates to the matching run without resorting rows", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-live-update-admin@mave.io")
    space = admin.current_space_membership.space

    older_run = create_succeeded_run!(space.hash, "OlderLiveRuntime")
    newer_run = create_succeeded_run!(space.hash, "NewerLiveRuntime")

    {:ok, view, html} = live(conn, "/flow/runs")

    assert_row_before(html, newer_run.id, older_run.id)

    fail_run!(older_run, "live update failed")
    Flow.Events.broadcast_updated(older_run.id, %{"status" => "failed"})

    html = render(view)

    assert_row_before(html, newer_run.id, older_run.id)
    assert has_element?(view, "#run-row-#{older_run.id}", "live update failed")
    assert has_element?(view, "#run-row-#{older_run.id}", "failed")
    assert has_element?(view, "#run-row-#{newer_run.id}", "NewerLiveRuntime")
    refute has_element?(view, "#run-row-#{newer_run.id}", "live update failed")
  end

  test "active rows keep estimates compact and explain the stage in the panel", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-estimate@mave.io")
    run = create_succeeded_run!(admin.current_space_membership.space.hash, "ActiveEstimate")
    run |> Run.changeset(%{status: "running", completed_at: nil}) |> Repo.update!()
    update_step_run!(run.id, "manifest", %{status: "queued", started_at: nil, completed_at: nil})

    update_step_run!(run.id, "source", %{
      status: "executing",
      step_type: "media.transcode_h264_ladder",
      completed_at: nil,
      execution_metadata: %{
        "progress" => %{"source" => "encoding_booster", "percent" => 42, "stage" => "transcode"}
      }
    })

    {:ok, view, _html} = live(conn, "/flow/runs")
    active = "#active-step-#{run.id}-source"
    assert has_element?(view, active, "H.264 ladder")
    assert has_element?(view, active <> " [title='~42% encoding (estimated)']", "~42%")
    refute has_element?(view, active, "estimated")
    refute has_element?(view, "#step-summary-#{run.id}", "waiting")
    view |> element("#toggle-run-#{run.id}") |> render_click()
    assert has_element?(view, "#run-step-#{run.id}-source summary", "~42%")
    assert has_element?(view, "#run-step-#{run.id}-source", "~42% encoding (estimated)")
    assert has_element?(view, "#run-step-#{run.id}-manifest", "queued")
  end

  test "interleaved progress stays with the matching video and domain", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-concurrent@mave.io")

    first_space =
      admin.current_space_membership.space
      |> Ecto.Changeset.change(hash: Space.shared_trial_hash())
      |> Repo.update!()

    {:ok, other_user} = Accounts.create_user("other-concurrent@example.com")

    second_space =
      other_user.current_space_membership.space
      |> Ecto.Changeset.change(hash: Space.shared_trial_hash())
      |> Repo.update!()

    {:ok, first_embed} = Embeds.create_video_embed(first_space, %{"name" => "First video"})
    {:ok, second_embed} = Embeds.create_video_embed(second_space, %{"name" => "Second video"})
    Repo.insert!(%Domain{space_id: first_space.id, domain: "first.example.com"})
    Repo.insert!(%Domain{space_id: second_space.id, domain: "second.example.com"})
    first = create_succeeded_run!(first_space.hash, first_embed.hash)
    second = create_succeeded_run!(second_space.hash, second_embed.hash)

    for run <- [first, second] do
      run |> Run.changeset(%{status: "running", completed_at: nil}) |> Repo.update!()

      for step_id <- ["source", "manifest"] do
        update_step_run!(run.id, step_id, %{
          status: "executing",
          completed_at: nil,
          execution_metadata: %{"progress" => %{"percent" => 10.0}}
        })
      end
    end

    {:ok, view, _html} = live(conn, "/flow/runs?status=running")
    view |> element("#toggle-run-#{first.id}") |> render_click()

    for {run, percent} <- [{first, 35.0}, {second, 70.0}, {first, 55.0}] do
      update_step_run!(run.id, "manifest", %{
        execution_metadata: %{"progress" => %{"percent" => percent}}
      })

      Flow.Events.broadcast_updated(run.id, %{"step_id" => "manifest", "progress" => percent})
      render(view)
      assert has_element?(view, "#run-row-#{first.id}", "first.example.com")
      refute has_element?(view, "#run-row-#{first.id}", "second.example.com")
      assert has_element?(view, "#run-row-#{second.id}", "second.example.com")
      assert has_element?(view, "#run-row-#{first.id}", first_space.hash <> first_embed.hash)
      assert has_element?(view, "#run-row-#{second.id}", second_space.hash <> second_embed.hash)
      assert has_element?(view, "#run-steps-#{first.id}")
      refute has_element?(view, "#run-steps-#{second.id}")
    end

    assert has_element?(view, "#active-step-#{first.id}-manifest", "55%")
    assert has_element?(view, "#active-step-#{second.id}-manifest", "70%")
    update_step_run!(first.id, "source", %{status: "succeeded", completed_at: DateTime.utc_now()})
    Flow.Events.broadcast_updated(first.id, %{"step_status" => "succeeded"})
    render(view)
    refute has_element?(view, "#active-step-#{first.id}-source")
    assert has_element?(view, "#active-step-#{second.id}-source")
    assert has_element?(view, "#step-progress-#{first.id}-source[data-status=succeeded]")
    assert has_element?(view, "#step-progress-#{second.id}-source[data-status=executing]")
    assert has_element?(view, "#step-summary-#{first.id}", "1/2 done")
    assert has_element?(view, "#active-step-#{first.id}-manifest", "55%")
  end

  test "a new upload appears in the live history without a reload", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-started@mave.io")
    space = admin.current_space_membership.space
    ensure_run_embed!(space.hash, "StartedLive")
    {:ok, template} = Flow.create_template(%{"slug" => "started_live", "name" => "Live"})
    {:ok, _} = Flow.create_version(template.id, %{"definition" => @definition})
    {:ok, view, _} = live(conn, "/flow/runs")
    {:ok, failed, _} = live(conn, "/flow/runs?status=failed")

    {:ok, run} =
      Flow.start_run(template.slug, %{"space_hash" => space.hash, "embed_hash" => "StartedLive"},
        enqueue: false
      )

    render(view)
    assert has_element?(view, "#run-row-#{run.id}", "StartedLive")
    refute has_element?(failed, "#run-row-#{run.id}")
    Flow.Events.broadcast_updated(run.id, %{"status" => "running"})
    assert length(Regex.scan(~r/id="run-row-#{run.id}"/, render(view))) == 1

    view |> element("#toggle-run-#{run.id}") |> render_click()
    ensure_run_embed!(space.hash, "NextLive")

    {:ok, next} =
      Flow.start_run(template.slug, %{"space_hash" => space.hash, "embed_hash" => "NextLive"},
        enqueue: false
      )

    render(view)
    assert has_element?(view, "#run-steps-#{run.id}")
    refute has_element?(view, "#run-row-#{next.id}")
    view |> element("#close-run") |> render_click()
    assert has_element?(view, "#run-row-#{next.id}")
  end

  test "a direct link opens its real page and preserves every other row", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-link@mave.io")
    space = admin.current_space_membership.space
    older = create_failed_run!(space.hash, "Old")
    for i <- 1..25, do: create_succeeded_run!(space.hash, "Recent#{i}")
    {:ok, view, html} = live(conn, "/flow/runs?run=#{older.id}")
    assert has_element?(view, "#run-details #run-steps-#{older.id}")
    assert length(Regex.scan(~r/id="run-row-/, html)) == 1
    view |> element("#close-run") |> render_click()
    html = render_click(view, "previous_page", %{})
    refute has_element?(view, "#run-row-#{older.id}")
    assert length(Regex.scan(~r/id="run-row-/, html)) == 25
  end

  test "/flow/runs ignores realtime updates for runs outside the current page", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-offscreen-update-admin@mave.io")
    space = admin.current_space_membership.space

    offscreen_run = create_succeeded_run!(space.hash, "OffscreenLiveRuntime")
    for i <- 1..24, do: create_succeeded_run!(space.hash, "History#{i}")
    visible_run = create_succeeded_run!(space.hash, "VisibleLiveRuntime")
    {:ok, view, html} = live(conn, "/flow/runs")

    assert html =~ visible_run.id

    refute html =~ offscreen_run.id
    Flow.Events.broadcast_updated(offscreen_run.id, %{"status" => "running"})
    Flow.Events.broadcast_updated(offscreen_run.id, %{"status" => "succeeded"})

    html = render(view)

    assert html =~ visible_run.id
    refute html =~ offscreen_run.id
  end

  test "/flow/runs can focus the run list on a selected step type", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-step-drilldown-admin@mave.io")
    space = admin.current_space_membership.space

    run = create_succeeded_run!(space.hash, "SourceRuntime")

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded&step_type=source.resolve")

    assert html =~ "source.resolve"
    assert html =~ "SourceRuntime"
    html = view |> element("#toggle-run-#{run.id}") |> render_click()
    assert has_element?(view, "#run-step-#{run.id}-source", "total 30s")
    assert html =~ "deps 10s / queue 10s / exec 10s"
  end

  test "/flow/runs renders multi-part durations for cold starts", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-cold-start-admin@mave.io")
    space = admin.current_space_membership.space

    run =
      create_succeeded_run!(space.hash, "ColdStartRuntime",
        seconds: [run: 615, manifest: 163, dependency: 46, queue: 62]
      )

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded")

    assert html =~ "ColdStartRuntime"
    assert html =~ "total 10m 15s"
    html = view |> element("#toggle-run-#{run.id}") |> render_click()
    assert has_element?(view, "#run-step-#{run.id}-manifest", "total 2m 43s")
    assert html =~ "deps 46s / queue 1m 2s / exec 55s"
  end

  test "/flow/runs can focus the run list from a throughput bucket", %{conn: conn} do
    {admin, conn} = authenticated_conn(conn, "runs-throughput-admin@mave.io")
    space = admin.current_space_membership.space

    selected_run = create_succeeded_run!(space.hash, "BucketRuntime")

    space.hash
    |> create_succeeded_run!("OldBucketRuntime")
    |> move_run_inserted_at!(DateTime.add(selected_run.inserted_at, -2 * 60 * 60, :second))

    bucket = hour_bucket(selected_run.inserted_at)
    bucket_id = "throughput-bucket-#{DateTime.to_unix(bucket)}"

    {:ok, view, html} = live(conn, "/flow/runs?status=succeeded")

    assert html =~ "BucketRuntime"
    assert html =~ "OldBucketRuntime"
    assert has_element?(view, "##{bucket_id}")

    html =
      view
      |> element("##{bucket_id}")
      |> render_click()

    assert html =~ "UTC"
    assert html =~ "Clear time"
    assert html =~ "BucketRuntime"
    refute html =~ "OldBucketRuntime"
    assert has_element?(view, "##{bucket_id}[aria-current=true]")
    assert has_element?(view, "nav[aria-label='Run status'] a:first-child span:last-child", "1")

    send(view.pid, :refresh_dashboard)
    assert has_element?(view, "##{bucket_id}[aria-current=true]")
    view |> element("##{bucket_id}") |> render_click()
    refute has_element?(view, "#clear-time-filter")
    assert has_element?(view, "#flow-runs-table", "OldBucketRuntime")
    assert has_element?(view, "nav[aria-label='Run status'] a:first-child span:last-child", "2")
  end

  defp authenticated_conn(conn, email) do
    assert {:ok, user} = Accounts.create_user(email)
    login_token = Accounts.generate_user_login_token(user)
    assert {:ok, {logged_in_user, persisted_login_token}} = Accounts.login_user(login_token)
    session_token = Accounts.generate_user_session_token(persisted_login_token, logged_in_user)

    conn =
      conn
      |> with_manage_host()
      |> init_test_session(user_token: session_token)

    {logged_in_user, conn}
  end

  defp ensure_run_embed!(space_hash, embed_hash) do
    unless Repo.get_by(Embed, hash: embed_hash) do
      space = Repo.get_by!(Space, hash: space_hash)

      %Embed{}
      |> Embed.changeset(%{hash: embed_hash, space_id: space.id, type: :video})
      |> Repo.insert!()
    end
  end

  defp create_failed_run!(space_hash, embed_hash) do
    create_terminal_run!(space_hash, embed_hash, "failed")
  end

  defp unique_hash(prefix), do: "#{prefix}_#{System.unique_integer([:positive])}"

  defp create_succeeded_run!(space_hash, embed_hash) do
    create_terminal_run!(space_hash, embed_hash, "succeeded")
  end

  defp create_succeeded_run!(space_hash, embed_hash, opts) do
    create_terminal_run!(space_hash, embed_hash, "succeeded", opts)
  end

  defp create_terminal_run!(space_hash, embed_hash, status, opts \\ []) do
    ensure_run_embed!(space_hash, embed_hash)
    slug = "runs_#{System.unique_integer([:positive])}"
    {:ok, template} = Flow.create_template(%{"slug" => slug, "name" => "Runs Publish"})
    {:ok, _version} = Flow.create_version(template.id, %{"definition" => @definition})

    {:ok, run} =
      Flow.start_run(
        template.slug,
        %{
          "space_hash" => space_hash,
          "embed_hash" => embed_hash,
          "input_url" => "https://example.com/video.mp4"
        },
        enqueue: false
      )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    seconds = Keyword.get(opts, :seconds, [])
    run_seconds = Keyword.get(seconds, :run, 600)
    manifest_seconds = Keyword.get(seconds, :manifest, 540)
    dependency_seconds = Keyword.get(seconds, :dependency, 120)
    queue_seconds = Keyword.get(seconds, :queue, 180)
    execution_seconds = max(manifest_seconds - dependency_seconds - queue_seconds, 0)

    source_inserted_at = DateTime.add(now, -580, :second)
    source_scheduled_at = DateTime.add(now, -570, :second)
    source_started_at = DateTime.add(now, -560, :second)
    source_completed_at = DateTime.add(now, -550, :second)
    step_inserted_at = DateTime.add(now, -manifest_seconds, :second)
    step_scheduled_at = DateTime.add(now, -(manifest_seconds - dependency_seconds), :second)
    step_started_at = DateTime.add(now, -execution_seconds, :second)

    update_step_run!(
      run.id,
      "source",
      %{
        status: "succeeded",
        attempt: 1,
        scheduled_at: source_scheduled_at,
        started_at: source_started_at,
        completed_at: source_completed_at,
        execution_metadata: %{
          "executor" => "inline",
          "runtime" => %{
            "pod_name" => "mave-core-blue-1",
            "node_name" => "api-node-1",
            "pod_ip" => "10.0.0.10"
          }
        }
      },
      source_inserted_at
    )

    update_step_run!(
      run.id,
      "manifest",
      %{
        status: status,
        attempt: 1,
        error: if(status == "failed", do: "ffmpeg exited 1"),
        scheduled_at: step_scheduled_at,
        started_at: step_started_at,
        completed_at: now,
        execution_metadata: %{
          "executor" => "flame",
          "flame_call_ms" => execution_seconds * 1000,
          "runtime" => %{
            "pod_name" => "flame-runner-a",
            "node_name" => "compute-node-1",
            "pod_ip" => "10.0.1.20"
          }
        }
      },
      step_inserted_at
    )

    run
    |> Run.changeset(%{
      status: status,
      error: if(status == "failed", do: "required step failed"),
      started_at: DateTime.add(now, -run_seconds, :second),
      completed_at: now
    })
    |> Repo.update!()
  end

  defp update_step_run!(run_id, step_id, attrs) do
    StepRun
    |> Repo.get_by!(flow_run_id: run_id, step_id: step_id)
    |> StepRun.changeset(attrs)
    |> Repo.update!()
  end

  defp update_step_run!(run_id, step_id, attrs, inserted_at) do
    StepRun
    |> Repo.get_by!(flow_run_id: run_id, step_id: step_id)
    |> Ecto.Changeset.change(inserted_at: inserted_at)
    |> Repo.update!()
    |> StepRun.changeset(attrs)
    |> Repo.update!()
  end

  defp put_ffmpeg_performance!(run_id) do
    StepRun
    |> Repo.get_by!(flow_run_id: run_id, step_id: "manifest")
    |> StepRun.changeset(%{
      execution_metadata: %{
        "executor" => "flame",
        "runtime" => %{
          "hardware_profile" => "scaleway-gp1-s",
          "pod_name" => "flame-runner-b",
          "node_name" => "media-node-1"
        },
        "progress" => %{
          "source" => "ffmpeg",
          "status" => "completed",
          "codec" => "h264",
          "size" => "ladder",
          "variants" => ["sd", "hd"],
          "preset" => "veryfast",
          "fps" => 72.5,
          "speed_x" => 2.4,
          "ffmpeg_elapsed_ms" => 24_800
        }
      }
    })
    |> Repo.update!()
  end

  defp put_booster_execution!(run_id, execution_metadata) do
    StepRun
    |> Repo.get_by!(flow_run_id: run_id, step_id: "manifest")
    |> StepRun.changeset(%{
      step_type: "media.transcode_h264_ladder",
      execution_metadata: execution_metadata
    })
    |> Repo.update!()
  end

  defp move_run_inserted_at!(run, inserted_at) do
    run
    |> Ecto.Changeset.change(inserted_at: inserted_at)
    |> Repo.update!()
  end

  defp fail_run!(run, error) do
    run
    |> Run.changeset(%{
      status: "failed",
      error: error,
      completed_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    })
    |> Repo.update!()
  end

  defp assert_row_before(html, first_run_id, second_run_id) do
    assert {first_index, _} = :binary.match(html, "run-row-#{first_run_id}")
    assert {second_index, _} = :binary.match(html, "run-row-#{second_run_id}")
    assert first_index < second_index
  end

  defp hour_bucket(%DateTime{} = datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> Map.put(:minute, 0)
    |> Map.put(:second, 0)
  end

  defp with_manage_host(conn) do
    case System.get_env("MAVE_MANAGE_HOST") do
      host when is_binary(host) and host != "" -> %{conn | host: host}
      _ -> conn
    end
  end

  defp restore_env(key, nil), do: Application.delete_env(:mave_core, key)
  defp restore_env(key, value), do: Application.put_env(:mave_core, key, value)

  def flow_runs_inspection_actions(%{run: run, step: nil}) do
    [%{label: "Metrics run", to: "https://grafana.example/runs/#{run.id}"}]
  end

  def flow_runs_inspection_actions(%{step: step}) do
    [%{label: "Metrics #{step.step_id}", to: "https://grafana.example/steps/#{step.step_id}"}]
  end
end
