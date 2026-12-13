defmodule MaveCore.Transcription.SoundCues do
  @moduledoc "Adds locally detected sounds to gaps in generated subtitles."
  require Logger

  alias MaveCore.Flow.Steps.Support
  alias MaveCore.Languages
  alias MaveCore.Transcription.MistralTranslator

  @labels %{
    "music" => {"muziek", "music"},
    "phone" => {"telefoon rinkelt", "phone rings"},
    "bark" => {"hond blaft", "dog barks"},
    "laughter" => {"gelach", "laughter"},
    "applause" => {"applaus", "applause"},
    "cheering" => {"gejuich", "cheering"},
    "crying" => {"gesnik", "sobbing"},
    "baby" => {"baby huilt", "baby cries"},
    "scream" => {"geschreeuw", "screaming"},
    "thunder" => {"donder", "thunder"},
    "horn" => {"getoeter", "horn honks"},
    "doorbell" => {"deurbel", "doorbell rings"},
    "knock" => {"geklop", "knocking"},
    "alarm" => {"wekker gaat af", "alarm clock rings"},
    "siren" => {"sirene", "siren"}
  }

  def add(cues, _, _, []), do: cues

  def add(cues, language, duration, events) do
    with lang when is_binary(lang) <- Languages.normalize_media_language(language),
         [_ | _] = sounds <- place(cues, events, duration),
         labels when is_map(labels) <- localize(sounds, lang) do
      captions =
        Enum.map(sounds, fn sound ->
          %{
            start: sound.start,
            end: sound.end,
            text: "[" <> Map.fetch!(labels, sound.label) <> "]",
            sound: true,
            words: []
          }
        end)

      Enum.sort_by(cues ++ captions, & &1.start)
    else
      _ -> cues
    end
  end

  def detect(write_audio) do
    root = System.get_env("MAVE_YAMNET_DIR", "/opt/yamnet")

    Support.with_temp_dir("sounds", fn dir ->
      with true <- File.regular?(Path.join(root, "yamnet.tflite")),
           {:ok, ffmpeg} <- Support.find_ffmpeg(),
           {:ok, input} <- Support.tmp_file_path(dir, "audio", "bin"),
           {:ok, pcm} <- Support.tmp_file_path(dir, "samples", "pcm"),
           {:ok, output} <- Support.tmp_file_path(dir, "events", "json"),
           :ok <- write_audio.(input),
           {_, 0} <-
             Support.run_media_cmd(ffmpeg, [
               "-v",
               "error",
               "-i",
               input,
               "-vn",
               "-ac",
               "1",
               "-ar",
               "16000",
               "-f",
               "s16le",
               pcm
             ]),
           {_, 0} <- Support.run_yamnet(root, pcm, output),
           {:ok, body} <- Support.read_tmp_file(output),
           {:ok, events} when is_list(events) <- Jason.decode(body) do
        events
      else
        _ -> unavailable()
      end
    end)
  rescue
    _ -> unavailable()
  end

  defp unavailable do
    Logger.warning("Sound detection unavailable, continuing with speech subtitles")
    []
  end

  # Scan the timeline once. An event can start during a reading hold and
  # still be audible in the following gap. Show each event at most once.
  defp place(cues, events, duration) do
    valid_events =
      for [label, start, stop] <- events,
          is_map_key(@labels, label),
          is_number(start),
          is_number(stop),
          start >= 0,
          stop > start,
          do: {label, start, stop}

    {sounds, _} =
      Enum.reduce(valid_events, {[], cues}, fn {label, start, stop}, {sounds, remaining} ->
        start =
          case sounds do
            [last | _] -> max(start, last.end + 0.04)
            [] -> start
          end

        case gap(remaining, start, min(stop, duration || stop)) do
          {:ok, from, until, rest} ->
            cue = %{start: from, end: until, label: label}
            {[cue | sounds], rest}

          :none ->
            {sounds, Enum.drop_while(remaining, &(&1.end + 0.04 <= start))}
        end
      end)

    Enum.reverse(sounds)
  end

  defp localize(sounds, language) when language in ["nl", "en"] do
    Map.new(sounds, fn %{label: label} ->
      {nl, en} = Map.fetch!(@labels, label)
      {label, if(language == "nl", do: nl, else: en)}
    end)
  end

  # Only send distinct, fixed sound names to the existing subtitle translator.
  defp localize(sounds, language) do
    unique = Enum.uniq_by(sounds, & &1.label)

    segments =
      Enum.map(unique, fn sound ->
        {_, text} = Map.fetch!(@labels, sound.label)
        %{start: sound.start, end: sound.end, text: text}
      end)

    provider = Application.get_env(:mave_core, :subtitle_translation_provider, MistralTranslator)
    input = %{text: Enum.map_join(segments, " ", & &1.text), segments: segments}

    with {:ok, %{segments: translated}} when length(translated) == length(unique) <-
           provider.translate(input,
             source_language: "en",
             target_language: language,
             vocabulary: []
           ),
         true <- Enum.all?(translated, &valid_label?/1) do
      Enum.zip_with(unique, translated, fn sound, segment ->
        {sound.label, String.trim(segment.text)}
      end)
      |> Map.new()
    else
      _ -> translation_failed()
    end
  rescue
    _ -> translation_failed()
  end

  defp valid_label?(%{text: text}) when is_binary(text) do
    String.trim(text) != "" and String.length(text) <= 40 and
      not String.contains?(text, ["<", ">", "[", "]", "\r", "\n"])
  end

  defp valid_label?(_), do: false

  defp translation_failed do
    Logger.warning("Sound label translation unavailable, continuing with speech subtitles")
    nil
  end

  defp gap(_, start, stop) when stop - start < 1.0, do: :none

  defp gap([cue | rest], start, stop) when cue.start - start < 1.04 do
    gap(rest, max(start, cue.end + 0.04), stop)
  end

  defp gap(remaining, start, stop) do
    limit =
      case remaining do
        [next | _] -> min(stop, next.start - 0.04)
        [] -> stop
      end

    {:ok, start, min(limit, start + 3.0), remaining}
  end
end
