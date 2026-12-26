defmodule MaveCore.EncodingBooster.Policy do
  @moduledoc """
  Optional deployment policy for steps that would use the CPU booster.

  Configure `:mave_core, :encoding_booster_policy` with a trusted module. Its
  `run/3` callback can reserve capacity around the supplied function, execute
  the regular step on the current worker, or return `:busy` before starting
  work. The queue retains ownership of retries. Never choose an executor from
  request data. The default is the configured booster with its usual fallback.

  Pass `{:inline, processor}` to substitute a synchronous media operation
  while retaining the step's storage and publication logic. See
  `MaveCore.Media.Operation`. Retry a declined step only if no previous
  operation in the step could have published an artifact.

  `persisted/1` runs inside the success transaction for booster results.
  Use it only to reconcile local records for the exact saved attempt. It
  must not perform network calls or start new work.
  """

  @callback run(map(), map(), (:booster
                               | :inline
                               | {:inline, MaveCore.Media.Operation.processor()} ->
                                 tuple() | :declined)) :: tuple() | :busy
  @callback persisted(struct()) :: term()
  @optional_callbacks persisted: 1

  def run(step, context, execute) do
    case Application.get_env(:mave_core, :encoding_booster_policy) do
      nil -> execute.(:booster)
      module -> module.run(step, context, execute)
    end
  end

  def persisted(%{execution_metadata: %{"executor" => "encoding_booster"}} = step) do
    module = Application.get_env(:mave_core, :encoding_booster_policy)

    if module && Code.ensure_loaded?(module) && function_exported?(module, :persisted, 1),
      do: module.persisted(step)
  end

  def persisted(_), do: :ok
end
