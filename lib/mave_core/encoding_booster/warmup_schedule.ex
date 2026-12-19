defmodule MaveCore.EncodingBooster.WarmupSchedule do
  @moduledoc """
  Decides which upload hooks are worth a booster warmup.

  A warmup exists to overlap a serverless cold start with the last part of an
  upload. Capacity that is started earlier than that is billed while it idles
  and has usually been reclaimed again by the time the upload finishes. Warmups
  are therefore limited to the moments when processing is close:

    * `:pre_create` - only for uploads small enough to finish before a progress
      hook can react;
    * `:post_receive` - only when the upload is expected to finish within the
      lead time, based on its average rate since it was created;
    * `:post_finish` - always, to bridge the gap until the first encode starts.

  The decision is stateless, so every node that receives a hook reaches the same
  answer without shared storage. Uploads without a known size or start time are
  warmed when they finish.
  """

  @default_lead_ms 45_000
  @default_immediate_bytes 256 * 1024 * 1024

  @type event :: :pre_create | :post_receive | :post_finish
  @type progress :: %{
          optional(:size) => non_neg_integer() | nil,
          optional(:offset) => non_neg_integer() | nil,
          optional(:started_at) => integer() | nil,
          optional(:now) => integer()
        }

  @doc """
  Returns whether a warmup should start for `event`.

  `progress` carries the declared upload `:size` and received `:offset` in
  bytes, and the `:started_at` and `:now` Unix times in seconds.
  """
  @spec due?(event(), progress(), keyword()) :: boolean()
  def due?(event, progress \\ %{}, opts \\ [])

  def due?(:post_finish, _progress, _opts), do: true

  def due?(:pre_create, progress, opts) do
    case Map.get(progress, :size) do
      size when is_integer(size) and size >= 0 -> size <= immediate_bytes(opts)
      _unknown -> false
    end
  end

  def due?(:post_receive, progress, opts) do
    with size when is_integer(size) and size >= 0 <- Map.get(progress, :size),
         offset when is_integer(offset) and offset >= 0 <- Map.get(progress, :offset) do
      remaining = max(size - offset, 0)

      case remaining_ms(remaining, offset, progress) do
        nil -> remaining <= immediate_bytes(opts)
        remaining_ms -> remaining_ms <= lead_ms(opts)
      end
    else
      _unknown -> false
    end
  end

  def due?(_event, _progress, _opts), do: false

  defp remaining_ms(0, _offset, _progress), do: 0

  defp remaining_ms(remaining, offset, progress) when offset > 0 do
    now = Map.get(progress, :now) || System.system_time(:second)

    case Map.get(progress, :started_at) do
      started_at when is_integer(started_at) and now > started_at ->
        remaining * (now - started_at) * 1_000 / offset

      _unknown ->
        nil
    end
  end

  defp remaining_ms(_remaining, _offset, _progress), do: nil

  defp lead_ms(opts), do: setting(opts, :warmup_lead_ms, @default_lead_ms)

  defp immediate_bytes(opts),
    do: setting(opts, :warmup_immediate_bytes, @default_immediate_bytes)

  defp setting(opts, key, default) do
    config = Application.get_env(:mave_core, :encoding_booster, [])

    case Keyword.get(opts, key, Keyword.get(config, key, default)) do
      value when is_integer(value) and value >= 0 -> value
      _invalid -> default
    end
  end
end
