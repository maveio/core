defmodule MaveCore.Playback.EmbedCode do
  @moduledoc false

  # Both the copyable snippet and the hosted watch page reserve space before
  # the custom element is defined, using the same poster and aspect ratio.
  def player(video) do
    audio = match?(%{original: %{audio_only: true}}, video)
    poster = unless audio, do: Map.get(video, :snippet_player_poster)
    ratio = ratio(video)

    styles =
      [
        "display: block;",
        "width: 100%;",
        if(is_binary(poster) and poster != "",
          do: "background: center / contain no-repeat url(#{poster});"
        ),
        unless(audio, do: "aspect-ratio: #{ratio};")
      ]
      |> Enum.reject(&is_nil/1)

    %{
      tag: if(audio, do: "mave-audio", else: "mave-player"),
      id: video.public_id,
      attrs: video.player_attributes,
      styles: styles,
      poster: poster,
      ratio: ratio
    }
  end

  defp ratio(video) do
    source = Map.get(video, :aspect_ratio) || "16/9"

    case String.split(source, ~r/\s*[:\/]\s*/, parts: 2) do
      [w, h] ->
        if Enum.all?([w, h], &Regex.match?(~r/\A[1-9]\d*\z/, &1)),
          do: "#{w} / #{h}",
          else: "16 / 9"

      _ ->
        "16 / 9"
    end
  end

  def add_token(code, type, public_id, tag) when type in [:script, :clip] do
    String.replace(
      code,
      ~s(<#{tag} embed="#{public_id}"),
      ~s(<#{tag} embed="#{public_id}" token="YOUR_PLAYBACK_TOKEN")
    )
  end

  def add_token(code, type, _public_id, tag) when type in [:react, :vue] do
    token_prop = if type == :react, do: "token={playbackToken}", else: ":token=\"playbackToken\""
    code = String.replace(code, "<#{tag} embed=", "<#{tag} #{token_prop} embed=")

    """
    const playbackToken = "YOUR_PLAYBACK_TOKEN";

    """ <> code
  end
end
