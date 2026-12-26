defmodule MaveCore.Media.Operation do
  @moduledoc """
  Scope an optional processor to the current synchronous media step.

  The callback receives the operation, input reference and local destination.
  The step still owns publication. Return :ok only after validating the result,
  or :decline before publication to hand the step back to the dispatch policy.
  Never log input references, which may contain storage credentials.
  """
  @type task ::
          {:audio, binary(), binary(), non_neg_integer()}
          | {:peaks, number()}
          | {:thumbnail, binary(), number()}
          | {:storyboard, binary(), number(), pos_integer(), pos_integer()}
          | {:hls_audio, pos_integer()}
          | :hls_video
  @type processor :: (task(), binary(), binary() -> :ok | :decline | :cancelled)

  def with_processor(processor, step) when is_function(processor, 3) do
    tag = make_ref()
    previous = Process.put(__MODULE__, {tag, processor})

    try do
      step.()
    catch
      {^tag, result} -> result
    after
      if previous, do: Process.put(__MODULE__, previous), else: Process.delete(__MODULE__)
    end
  end

  def run(nil, _input, default), do: default.()

  def run({task, destination}, input, default) do
    case Process.get(__MODULE__) do
      nil ->
        default.()

      {tag, processor} ->
        case processor.(task, input, destination) do
          :ok -> {"", 0}
          :decline -> throw({tag, :declined})
          :cancelled -> throw({tag, {:error, :media_operation_cancelled}})
        end
    end
  end
end
