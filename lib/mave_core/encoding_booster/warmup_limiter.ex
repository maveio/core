defmodule MaveCore.EncodingBooster.WarmupLimiter do
  @moduledoc """
  Node-local count of booster warmup requests that are still being held.

  The serverless autoscaler starts one instance per concurrent request. Without
  a ceiling, overlapping upload hooks multiply the warm capacity instead of
  keeping it alive. Reservations are lock-free and never block an upload hook.
  """

  @profiles %{cpu: 1, gpu: 2}

  @doc """
  Reserves up to `wanted` warmup requests without exceeding `max_in_flight`.

  Returns how many requests may start. Release the same number afterwards.
  """
  @spec reserve(:cpu | :gpu, non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def reserve(profile, wanted, max_in_flight)
      when is_integer(wanted) and wanted > 0 and is_integer(max_in_flight) do
    ref = counters()
    index = Map.fetch!(@profiles, profile)
    in_flight = :atomics.add_get(ref, index, wanted)
    granted = wanted - min(max(in_flight - max_in_flight, 0), wanted)

    if granted < wanted, do: :atomics.sub(ref, index, wanted - granted)

    granted
  end

  def reserve(_profile, _wanted, _max_in_flight), do: 0

  @spec release(:cpu | :gpu, non_neg_integer()) :: :ok
  def release(profile, count) when is_integer(count) and count > 0 do
    :atomics.sub(counters(), Map.fetch!(@profiles, profile), count)
  end

  def release(_profile, _count), do: :ok

  @doc "Warmup requests currently held from this node."
  @spec in_flight(:cpu | :gpu) :: integer()
  def in_flight(profile), do: :atomics.get(counters(), Map.fetch!(@profiles, profile))

  defp counters do
    case :persistent_term.get(__MODULE__, nil) do
      nil -> create_counters()
      ref -> ref
    end
  end

  # Serialized on this node so concurrent first calls share one reference.
  defp create_counters do
    :global.trans(
      {__MODULE__, self()},
      fn ->
        case :persistent_term.get(__MODULE__, nil) do
          nil ->
            ref = :atomics.new(map_size(@profiles), signed: true)
            :persistent_term.put(__MODULE__, ref)
            ref

          ref ->
            ref
        end
      end,
      [node()]
    )
  end
end
