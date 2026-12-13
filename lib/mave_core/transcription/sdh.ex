defmodule MaveCore.Transcription.Sdh do
  @moduledoc "Publishes a separate SDH rendition alongside the dialogue track."

  alias MaveCore.Transcription.{SoundCues, SubtitleCues}

  def enabled?(%{automatic_subtitles_enabled: true}, audio_description),
    do: is_map(audio_description)

  def enabled?(_, _), do: false

  def attach(
        {:ok, output, artifacts} = result,
        {:generated, speech, duration, [_ | _] = events},
        %{"subtitle_sounds_enabled" => true},
        storage
      ) do
    language = output["language"]
    cues = SoundCues.add(speech, language, duration, events)

    cond do
      cues == [] ->
        {:error, :empty_subtitle_segments}

      cues == speech ->
        result

      true ->
        with {:ok, vtt} <- SubtitleCues.to_vtt(cues) do
          json =
            Jason.encode!(%{
              "text" => Enum.map_join(cues, " ", &String.replace(&1.text, ~r/\s+/u, " ")),
              "segments" => SubtitleCues.json_segments(cues)
            })

          output = Map.merge(output, %{"sound_events" => events, "sound_duration" => duration})
          publish(output, artifacts, storage, vtt, json)
        end
    end
  end

  def attach(result, _, _, _), do: result

  defp publish(output, artifacts, {storage, bucket, region}, vtt, json) do
    prefix = Path.rootname(output["subtitle_key"]) <> "_sdh"
    key = prefix <> ".vtt"
    json_key = prefix <> ".json"
    id = output["language"] <> "_sdh"
    uri = "s3://#{bucket}/#{key}"
    json_uri = "s3://#{bucket}/#{json_key}"

    with {:ok, _} <- storage.put_public(bucket, key, vtt, "text/vtt", region),
         {:ok, _} <- storage.put_public(bucket, json_key, json, "application/json", region) do
      track = %{
        "id" => id,
        "label" => output["subtitle"]["label"] <> " (SDH)",
        "language" => output["language"],
        "sdh" => true,
        "path" => uri,
        "src" => uri,
        "file_size" => byte_size(vtt)
      }

      extra = [
        %{
          name: "subtitle_#{id}",
          media_type: "text/vtt",
          uri: uri,
          size_bytes: byte_size(vtt),
          metadata: %{"type" => "subtitle", "language" => output["language"], "sdh" => true}
        },
        %{
          name: "subtitle_#{id}_json",
          media_type: "application/json",
          uri: json_uri,
          size_bytes: byte_size(json),
          metadata: %{
            "type" => "subtitle_json",
            "language" => output["language"],
            "sdh" => true,
            "default" => false
          }
        }
      ]

      output =
        if output["subtitles"] == [] do
          Map.merge(output, %{
            "subtitle" => track,
            "subtitle_key" => key,
            "subtitle_uri" => uri,
            "subtitle_json_key" => json_key,
            "subtitle_json_uri" => json_uri
          })
        else
          output
        end

      {:ok, Map.put(output, "subtitles", output["subtitles"] ++ [track]), artifacts ++ extra}
    else
      {:error, reason} -> {:error, {:sdh_upload_failed, reason}}
    end
  end
end
