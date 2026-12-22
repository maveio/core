defmodule MaveCore.Media.FrameRenderer do
  @moduledoc """
  Optional still-frame renderer for the image API and saved thumbnail selections.

  Configure `:mave_core, :image_frame_renderer` with a trusted module implementing
  `render/2`. The caller owns authorization, canonicalization, quotas, cache
  coordination and publication. A renderer can decline before calling the
  zero-argument segment reader. It must validate its result before returning
  bytes and must never publish an object itself. Return `:fallback` to use the
  normal FLAME renderer.

  A request describes one frame in the selected variant. Times are relative
  to the segment in microseconds. The reader returns the initialization
  section (when present) followed by the media bytes. Set a deadline in the
  renderer and return a single JPEG, WebP or AVIF at the requested dimensions.
  Leave the setting unset to use the standard renderer for every request.
  """

  alias MaveCore.Media.Manifest

  @type request :: %{
          space_hash: String.t(),
          embed_hash: String.t(),
          region: String.t(),
          version: non_neg_integer(),
          purpose: :public_api | :published_thumbnail,
          width: pos_integer(),
          height: pos_integer(),
          offset_us: non_neg_integer(),
          format: String.t()
        }

  @callback render(request(), (-> {:ok, binary()} | {:error, term()})) ::
              {:ok, binary()} | :fallback

  @doc false
  def try_render(ctx, format, reader) do
    with module when is_atom(module) and not is_nil(module) <-
           Application.get_env(:mave_core, :image_frame_renderer),
         true <- eligible?(ctx),
         {w, h} <- dimensions(ctx.resolution, ctx.opts),
         true <- w > 0 and h > 0,
         {:ok, data} when is_binary(data) and byte_size(data) > 0 <-
           module.render(request(ctx, format, w, h), reader) do
      {:ok, data}
    else
      _ -> :fallback
    end
  rescue
    _ -> :fallback
  catch
    :exit, _ -> :fallback
  end

  defp request(ctx, format, width, height) do
    %{
      space_hash: ctx.space_hash,
      embed_hash: ctx.embed_hash,
      region: ctx.region,
      version: get_in(ctx.manifest.video || %{}, [:version]) || 0,
      purpose: ctx.purpose,
      width: width,
      height: height,
      offset_us: max(0, round((ctx.time - ctx.segment_info.start) * 1_000_000)),
      format: format
    }
  end

  # A legacy, unversioned fallback playlist cannot establish which video
  # its bytes belong to. Keep it on the existing local path.
  defp eligible?(ctx) do
    ctx.source_asset_base == Manifest.asset_base_path(ctx.embed_hash, ctx.manifest) and
      Enum.all?(
        [ctx.variant_path, ctx.segment_info.segment, ctx.segment_info[:init]],
        &relative?/1
      )
  end

  defp relative?(nil), do: true

  defp relative?(path) do
    path
    |> String.split("/")
    |> Enum.all?(&(&1 not in ["", ".", ".."] and Regex.match?(~r/\A[a-zA-Z0-9._-]+\z/, &1)))
  end

  defp dimensions({w, h}, opts) when w > 0 and h > 0 do
    case {opts[:long_edge], opts[:width], opts[:height]} do
      {edge, _, _} when is_integer(edge) ->
        {even(w * edge / max(w, h)), even(h * edge / max(w, h))}

      {_, width, height} when is_integer(width) and is_integer(height) ->
        {width, height}

      {_, width, _} when is_integer(width) ->
        {width, round(width * h / w)}

      {_, _, height} when is_integer(height) ->
        {round(height * w / h), height}

      _ ->
        {w, h}
    end
  end

  defp dimensions(_, _), do: :fallback

  defp even(n), do: div(round(n), 2) * 2
end
