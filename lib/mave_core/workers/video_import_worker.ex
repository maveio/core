defmodule MaveCore.Workers.VideoImportWorker do
  @moduledoc """
  Lists a remote library, copies its next videos, and ends imports nobody finished.
  """
  use Oban.Worker,
    queue: :flow_low,
    max_attempts: 5,
    unique: [
      period: :infinity,
      keys: [:import_id, :step],
      states: [:available, :scheduled, :executing, :retryable]
    ]

  alias MaveCore.VideoImports

  # Checking back counts as an attempt, so the default backoff would keep growing.
  @impl true
  def backoff(_job), do: 30

  @impl true
  def perform(%Oban.Job{args: %{"import_id" => id, "step" => "list"}} = job) do
    case VideoImports.list_library(id) do
      {:wait, seconds} ->
        {:snooze, seconds}

      {:error, _reason} = error ->
        if job.attempt >= job.max_attempts, do: VideoImports.list_failed(id)
        error

      :ok ->
        :ok
    end
  end

  def perform(%Oban.Job{args: %{"import_id" => id, "step" => "copy"}} = job) do
    case VideoImports.copy_next(id) do
      {:wait, seconds} -> {:snooze, seconds}
      :ok -> :ok
    end
  rescue
    error ->
      if job.attempt >= job.max_attempts, do: VideoImports.interrupt(id)
      reraise error, __STACKTRACE__
  end

  def perform(%Oban.Job{args: %{"import_id" => id, "step" => "expire"}}) do
    case VideoImports.expire(id) do
      {:wait, seconds} -> {:snooze, seconds}
      :ok -> :ok
    end
  end
end
