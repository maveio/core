defmodule MaveCore.Transcription.Mistral do
  @moduledoc false

  alias MaveCore.Transcription.{SubtitleCues, Vocabulary}

  @default_model "voxtral-mini-2602"
  @pool_timeout_ms 30_000
  @receive_timeout_ms 30 * 60 * 1000

  def transcribe(audio_body, opts \\ []) when is_binary(audio_body) do
    transcribe_with(opts, fn api_key, model, granularity ->
      request_transcription(audio_body, api_key, opts, model, granularity)
    end)
  end

  def transcribe_url(file_url, opts \\ []) when is_binary(file_url) do
    transcribe_with(opts, fn api_key, model, granularity ->
      request_transcription_url(file_url, api_key, model, granularity, opts)
    end)
  end

  defp transcribe_with(opts, request) do
    model = transcription_model()

    with {:ok, api_key} <- fetch_api_key() do
      request_timed_transcription(
        &request.(api_key, model, &1),
        timestamp_granularity(model, opts)
      )
    end
  end

  defp request_timed_transcription(request, granularity) do
    with {:ok, response} <- request.(granularity) do
      case normalize_response(response.body, granularity) do
        {:error, :missing_transcription_timestamps} when granularity == "word" ->
          request_timed_transcription(request, "segment")

        result ->
          result
      end
    end
  end

  defp fetch_api_key do
    case System.get_env("MISTRAL_API_KEY") do
      api_key when is_binary(api_key) and api_key != "" -> {:ok, api_key}
      _ -> {:error, :mistral_api_key_missing}
    end
  end

  defp request_transcription(audio_body, api_key, opts, model, granularity) do
    filename = Keyword.get(opts, :filename, "audio.mp3")
    content_type = Keyword.get(opts, :content_type, "audio/mpeg")

    multipart =
      [
        {"file", {audio_body, filename: filename, content_type: content_type}},
        {"model", model},
        {"timestamp_granularities", granularity}
      ]

    bias = Enum.map(vocabulary(opts, model), &{"context_bias", &1})
    request(multipart ++ bias, api_key, :form_multipart)
  end

  defp request_transcription_url(file_url, api_key, model, granularity, opts) do
    body = %{
      "file_url" => file_url,
      "model" => model,
      "timestamp_granularities" => [granularity]
    }

    body =
      case vocabulary(opts, model) do
        [] -> body
        terms -> Map.put(body, "context_bias", terms)
      end

    request(body, api_key, :json)
  end

  defp vocabulary(opts, model) do
    terms = opts[:vocabulary] || []

    if Vocabulary.valid?(terms) do
      encode_vocabulary(terms, model)
    else
      []
    end
  end

  # Voxtral 2 requires underscores in multi-word context bias entries.
  defp encode_vocabulary(terms, model) when model in [@default_model, "voxtral-mini-latest"],
    do: Enum.map(terms, &String.replace(&1, ~r/ +/, "_"))

  defp encode_vocabulary(terms, _model), do: terms

  defp request(body, api_key, body_option) do
    options =
      [
        headers: [
          {"authorization", "Bearer #{api_key}"},
          {"accept", "application/json"}
        ],
        finch: [pool_timeout: @pool_timeout_ms],
        receive_timeout: @receive_timeout_ms,
        redirect: false,
        retry: :transient,
        max_retries: 3
      ]
      |> Keyword.put(body_option, body)

    case Req.post(MaveCore.Mistral.url("audio/transcriptions"), options) do
      {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
      {:ok, %{status: status, body: body}} -> {:error, {:mistral_request_failed, status, body}}
      {:error, reason} -> {:error, {:mistral_request_failed, reason}}
    end
  end

  defp transcription_model do
    case System.get_env("MISTRAL_TRANSCRIPTION_MODEL") do
      value when is_binary(value) ->
        case String.trim(value) do
          "" -> @default_model
          trimmed -> trimmed
        end

      _ ->
        @default_model
    end
  end

  # Word timestamps are supported by the pinned V2 model, but not by Voxtral 3.
  # Unknown model overrides retain the existing segment-only request.
  defp timestamp_granularity(model, opts) do
    case Keyword.get(opts, :timestamp_granularity) do
      value when value in [:word, "word"] -> "word"
      value when value in [:segment, "segment"] -> "segment"
      _ -> if model == @default_model, do: "word", else: "segment"
    end
  end

  defp normalize_response(%{"text" => text} = body, granularity) when is_binary(text) do
    transcription = %{
      text: String.trim(text),
      language: normalize_language(Map.get(body, "language")),
      segments: normalize_segments(body["segments"]),
      words: response_words(body, granularity)
    }

    validate_timings(transcription, granularity == "word" and not match?([_ | _], body["words"]))
  end

  defp normalize_response(body, _granularity), do: {:error, {:mistral_invalid_response, body}}

  # With word granularity, the provider can put word timings in `segments`.
  # Only keep the summary envelope for callers that also have usable word timings.
  defp validate_timings(%{text: text, words: [_ | _] = words} = transcription, true) do
    if SubtitleCues.usable_word_timings?(words, text) do
      segment = %{start: hd(words).start, end: List.last(words).end, text: text}
      {:ok, %{transcription | segments: [segment]}}
    else
      {:error, :missing_transcription_timestamps}
    end
  end

  defp validate_timings(%{text: "", words: []} = transcription, _word_segments?),
    do: {:ok, transcription}

  defp validate_timings(%{segments: [_ | _]} = transcription, _word_segments?),
    do: {:ok, transcription}

  defp validate_timings(%{text: text, words: words} = transcription, _word_segments?) do
    if SubtitleCues.usable_word_timings?(words, text),
      do: {:ok, transcription},
      else: {:error, :missing_transcription_timestamps}
  end

  defp response_words(body, granularity) do
    entries =
      case body["words"] do
        [_ | _] = words -> words
        _ -> if(granularity == "word", do: body["segments"], else: [])
      end

    if is_list(entries) do
      entries
      |> Enum.filter(&is_map/1)
      |> Enum.map(fn entry ->
        %{
          word: to_string(entry["word"] || entry["text"] || "") |> String.trim(),
          start: parse_float(entry["start"]),
          end: parse_float(entry["end"])
        }
      end)
      |> Enum.filter(&valid_word?/1)
    else
      []
    end
  end

  defp valid_word?(entry) do
    is_number(entry.start) and is_number(entry.end) and entry.start >= 0 and
      entry.end >= entry.start and entry.word != "" and not String.match?(entry.word, ~r/\s/u)
  end

  defp normalize_segments(segments) when is_list(segments) do
    segments
    |> Enum.filter(&is_map/1)
    |> Enum.map(fn segment ->
      %{
        start: parse_float(Map.get(segment, "start")),
        end: parse_float(Map.get(segment, "end")),
        text: segment |> Map.get("text", "") |> to_string() |> String.trim()
      }
    end)
    |> Enum.filter(fn segment ->
      is_number(segment.start) and is_number(segment.end) and segment.start >= 0 and
        segment.end > segment.start and segment.text != ""
    end)
  end

  defp normalize_segments(_), do: []

  defp normalize_language(language) when is_binary(language) do
    language
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> String.downcase(trimmed)
    end
  end

  defp normalize_language(_), do: nil

  defp parse_float(value) when is_float(value), do: value
  defp parse_float(value) when is_integer(value), do: value * 1.0

  defp parse_float(value) when is_binary(value) do
    case Float.parse(value) do
      {parsed, _rest} -> parsed
      :error -> nil
    end
  end

  defp parse_float(_), do: nil
end
