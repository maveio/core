defmodule MaveCore.Flow.RunIssues do
  @moduledoc """
  Queries shared by the run history and observers of video publication.

  An open issue belongs to the newest publication of a live video. A successful
  manifest ends the playback risk, even if background work continues.
  """
  import Ecto.Query

  alias MaveCore.Embeds.Embed
  alias MaveCore.Flow.{Run, StepRun, Version}
  alias MaveCore.Spaces.Space

  @stalled_minutes 30

  def stalled_minutes, do: @stalled_minutes

  def query(kind, now \\ DateTime.utc_now())

  def query("blocked", _) do
    # Match the immutable definition used by this run. Missing "required" means true.
    required_failure =
      from s in StepRun,
        join: v in Version,
        on: v.id == parent_as(:issue_run).flow_version_id,
        where: s.flow_run_id == parent_as(:issue_run).id and s.status == "failed",
        where:
          fragment(
            """
            EXISTS (SELECT 1 FROM jsonb_array_elements(?->'steps') AS step
                    WHERE step->>'id' = ? AND step->'required' IS DISTINCT FROM 'false'::jsonb)
            """,
            v.definition,
            s.step_id
          )

    from r in unpublished(),
      where: r.status == "failed" and exists(subquery(required_failure))
  end

  def query("stalled", now) do
    cutoff = DateTime.add(now, -@stalled_minutes, :minute)

    from r in unpublished(),
      where: r.status in ["queued", "running"] and r.updated_at <= ^cutoff,
      where: not exists(subquery(progress_after(cutoff)))
  end

  def query("warnings", _) do
    # A required failure terminates the run. Only optional failures can
    # coexist with a successful run.
    failures = from s in StepRun, where: s.status == "failed", select: s.flow_run_id
    from r in Run, where: r.status == "succeeded" and r.id in subquery(failures)
  end

  @doc "Restrict results to issues that became actionable after a given time."
  def since(query, "blocked", time) do
    where(query, [r], r.completed_at >= ^time)
  end

  def since(query, "stalled", time) do
    cutoff = DateTime.add(time, -@stalled_minutes, :minute)
    where(query, [r], r.updated_at > ^cutoff or exists(subquery(progress_after(cutoff))))
  end

  defp progress_after(cutoff) do
    from s in StepRun,
      where: s.flow_run_id == parent_as(:issue_run).id,
      where: s.updated_at > ^cutoff or s.scheduled_at > ^cutoff
  end

  defp unpublished do
    manifest =
      from s in StepRun,
        where: s.flow_run_id == parent_as(:issue_run).id and s.step_type == "manifest.build"

    published = where(manifest, [s], s.status == "succeeded")

    superseded =
      from later in Run,
        join: step in StepRun,
        on: step.flow_run_id == later.id and step.step_type == "manifest.build",
        where:
          later.inserted_at > parent_as(:issue_run).inserted_at and later.status != "cancelled",
        where: fragment("?->>'description_only' IS DISTINCT FROM 'true'", later.input),
        where:
          fragment(
            "?->>'space_hash' = ?->>'space_hash'",
            later.input,
            parent_as(:issue_run).input
          ),
        where:
          fragment(
            "?->>'embed_hash' = ?->>'embed_hash'",
            later.input,
            parent_as(:issue_run).input
          )

    from r in Run,
      as: :issue_run,
      join: e in Embed,
      as: :issue_video,
      on: e.hash == fragment("?->>'embed_hash'", r.input),
      join: space in Space,
      on: space.id == e.space_id and space.hash == fragment("?->>'space_hash'", r.input),
      where: e.type == :video and is_nil(e.deleted_at) and is_nil(space.deleted_at),
      where: fragment("?->>'description_only' IS DISTINCT FROM 'true'", r.input),
      where: fragment("? #>> '{resolution,kind}' IS DISTINCT FROM 'source_unusable'", r.context),
      where: exists(subquery(manifest)),
      where: not exists(subquery(published)) and not exists(subquery(superseded))
  end
end
