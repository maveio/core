defmodule MaveCore.Flow.RunIssuesTest do
  use MaveCore.DataCase, async: true

  alias MaveCore.{Accounts, Flow}
  alias MaveCore.Embeds.Embed
  alias MaveCore.Flow.{Resolution, Run, RunIssues, StepRun}

  @definition %{
    "steps" => [
      %{"id" => "source", "type" => "source.resolve", "name" => "Source"},
      %{
        "id" => "thumbnail",
        "type" => "media.extract_frame",
        "name" => "Thumbnail",
        "required" => false
      },
      %{
        "id" => "publish",
        "type" => "manifest.build",
        "name" => "Publish",
        "depends_on" => ["source"]
      }
    ]
  }

  setup do
    suffix = System.unique_integer([:positive])
    {:ok, user} = Accounts.create_user("issues-#{suffix}@example.org")
    space = user.current_space_membership.space
    embed = Repo.insert!(%Embed{hash: "issue#{suffix}", space_id: space.id})

    {:ok, template} =
      Flow.create_template(%{"slug" => "issues_#{suffix}", "name" => "Publication"})

    {:ok, _} = Flow.create_version(template.id, %{"definition" => @definition})
    input = %{"space_hash" => space.hash, "embed_hash" => embed.hash}
    %{template: template, input: input, embed: embed, space: space}
  end

  test "an optional failure allows publication and only appears under warnings", ctx do
    run = start(ctx)
    update_step(run, "source", status: "succeeded")
    update_step(run, "thumbnail", status: "failed")
    update_step(run, "publish", status: "succeeded")
    assert {:ok, %{status: "succeeded"}} = Flow.reconcile_run(run.id, enqueue_jobs: false)
    assert ids("warnings") == [run.id]
    assert ids("blocked") == []
    assert ids("stalled", later()) == []
  end

  test "only a terminal, required failure is actionable until resolved", ctx do
    run = start(ctx)
    update_step(run, "thumbnail", status: "failed")
    Repo.update!(change(run, status: "failed"))
    assert ids("blocked") == []
    Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [status: "running"])
    update_step(run, "source", status: "failed")
    assert ids("blocked") == []
    assert {:ok, %{status: "failed"}} = Flow.reconcile_run(run.id, enqueue_jobs: false)
    assert ids("blocked") == [run.id]
    assert {:ok, _} = Resolution.close_unusable_source(run.id)
    assert ids("blocked") == []
  end

  test "a replacement publication suppresses older incidents, unrelated work does not", ctx do
    failed = start(ctx)
    update_step(failed, "source", status: "failed")
    assert {:ok, _} = Flow.reconcile_run(failed.id, enqueue_jobs: false)
    _description = start(ctx, %{"description_only" => true})
    cancelled = start(ctx)
    Repo.update!(change(cancelled, status: "cancelled"))
    assert ids("blocked") == [failed.id]
    assert ids("stalled", later()) == []
    replacement = start(ctx)
    assert ids("blocked") == []
    assert ids("stalled", later()) == [replacement.id]
    update_step(replacement, "publish", status: "succeeded")
    assert ids("stalled", later()) == []
    assert ids("blocked") == []
  end

  test "queued work, future scheduling and progress use the most recent activity", ctx do
    run = start(ctx)
    now = DateTime.utc_now()
    assert ids("stalled", DateTime.add(now, 29, :minute)) == []
    assert ids("stalled", DateTime.add(now, 31, :minute)) == [run.id]
    due = DateTime.add(now, 45, :minute)
    update_step(run, "source", status: "scheduled", scheduled_at: due)
    assert ids("stalled", DateTime.add(now, 60, :minute)) == []
    assert ids("stalled", DateTime.add(due, 30, :minute)) == [run.id]
    update_step(run, "source", status: "executing", updated_at: DateTime.add(due, 29, :minute))
    assert ids("stalled", DateTime.add(due, 30, :minute)) == []
    assert ids("stalled", DateTime.add(due, 60, :minute)) == [run.id]
  end

  test "exclude missing publications, unrelated spaces and deleted videos", ctx do
    _other = start(ctx, %{"space_hash" => "other"})
    run = start(ctx)
    Repo.delete_all(from s in StepRun, where: s.flow_run_id == ^run.id and s.step_id == "publish")
    assert ids("stalled", later()) == []
    current = start(ctx)
    assert ids("stalled", later()) == [current.id]
    Repo.update!(change(ctx.embed, deleted_at: DateTime.utc_now()))
    assert ids("stalled", later()) == []
    update_step(current, "source", status: "failed")
    assert {:ok, _} = Flow.reconcile_run(current.id, enqueue_jobs: false)
    assert ids("blocked") == []
  end

  defp start(ctx, input \\ %{}) do
    {:ok, run} = Flow.start_run(ctx.template.slug, Map.merge(ctx.input, input), enqueue: false)
    run
  end

  defp update_step(run, id, fields) do
    from(s in StepRun, where: s.flow_run_id == ^run.id and s.step_id == ^id)
    |> Repo.update_all(set: fields)
  end

  defp ids(kind, now \\ DateTime.utc_now()) do
    RunIssues.query(kind, now) |> select([r], r.id) |> Repo.all()
  end

  defp later, do: DateTime.add(DateTime.utc_now(), 2, :hour)
end
