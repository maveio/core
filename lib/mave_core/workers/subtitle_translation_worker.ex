defmodule MaveCore.Workers.SubtitleTranslationWorker do
  @moduledoc false
  use Oban.Worker,
    queue: :flow_low,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:video_id, :target],
      states: [:available, :executing, :scheduled, :retryable]
    ]

  alias MaveCore.Assets
  alias MaveCore.Assets.{Subtitle, Video}
  alias MaveCore.Embeds.{Embed, Events}
  alias MaveCore.{Languages, Repo, Spaces}
  alias MaveCore.Transcription.SubtitleDocument
  import Ecto.Query

  def pending(%Video{id: id}) do
    worker = Oban.Worker.to_string(__MODULE__)

    from(j in Oban.Job,
      where:
        j.worker == ^worker and j.state in ["available", "scheduled", "executing", "retryable"],
      where: fragment("? @> ?", j.args, ^%{"video_id" => id}),
      order_by: j.id,
      select: {j.args, j.state}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {args, state} -> pending_rows(args, state) end)
  end

  def pending(nil), do: []

  def pending_rows(args, state) do
    language = args["target"]
    variants = if args["sdh_source_id"], do: [false, true], else: [false]

    for sdh <- variants do
      track = %Subtitle{language: language, sdh: sdh}

      %{
        id: "subtitle-translation-#{Subtitle.track_key(language, track)}",
        language: language,
        sdh: sdh,
        label: Subtitle.label(track),
        state: if(state == "executing", do: :processing, else: :queued)
      }
    end
  end

  def available?(space),
    do:
      space.automatic_subtitles_enabled and
        MaveCore.UsageLimits.can_translate_subtitles?(space) == :ok

  def enqueue(%Embed{} = embed, source_id, target) do
    embed = Repo.preload(embed, [:space, asset: :current_video], force: true)

    with :enabled <- if(available?(embed.space), do: :enabled, else: :disabled),
         %Video{} = video <- embed.asset.current_video,
         %Subtitle{sdh: false} = source <- Assets.get_subtitle_for_video(source_id, video.id),
         true <- source.language == Assets.subtitle_source_language(video),
         true <- is_binary(target) and Languages.spoken_language(target) != nil,
         false <- target_exists?(video.id, target),
         {:ok, editor} <- Assets.load_subtitle_document(embed, source.id) do
      quantity =
        Enum.sum(Enum.map(SubtitleDocument.cues(editor.document), &String.length(&1.text)))

      args = %{
        "embed_id" => embed.id,
        "video_id" => video.id,
        "source_id" => source.id,
        "sdh_source_id" => sdh_source_id(embed.space, video.id, source.language, target),
        "target" => target,
        "revision" => Base.encode16(editor.revision),
        "subtitle_vocabulary" => embed.space.subtitle_vocabulary,
        "quantity" => quantity
      }

      reserve_translation(embed, args)
    else
      :disabled -> {:error, :automatic_subtitles_disabled}
      _ -> {:error, :invalid_translation}
    end
  end

  defp sdh_source_id(space, video_id, language, target) do
    if space.automatic_subtitles_enabled and Spaces.audio_description_active?(space) do
      tracks =
        video_id
        |> Assets.subtitles_for_video()
        |> Enum.filter(& &1.sdh)
        |> Map.new(&{&1.language, &1.id})

      unless Map.has_key?(tracks, target), do: tracks[language]
    end
  end

  defp load_sdh(
         embed,
         %{"sdh_source_id" => id} = args,
         language
       )
       when is_binary(id) do
    if id == sdh_source_id(embed.space, args["video_id"], language, args["target"]) do
      Assets.load_subtitle_document(embed, id)
    else
      {:ok, nil}
    end
  end

  defp load_sdh(_, _, _), do: {:ok, nil}

  defp reserve_translation(embed, args) do
    Repo.transaction(fn ->
      with {:ok, job} <- Oban.insert(new(args)),
           :ok <- observe(:reserve_translation, [embed, job]) do
        job
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  @impl true
  def perform(%Oban.Job{args: args} = job) do
    case Repo.get(Embed, args["embed_id"]) do
      %Embed{deleted_at: nil} = embed ->
        embed = Repo.preload(embed, [:space, asset: :current_video])
        result = generate(embed, job)

        cond do
          result == :ok ->
            Events.broadcast_updated(embed.space_id, embed.id, %{
              "subtitle_translation" => "published"
            })

          match?({:cancel, _}, result) or job.attempt == job.max_attempts ->
            Events.broadcast_updated(embed.space_id, embed.id, %{
              "subtitle_translation" => "failed",
              "language" => args["target"]
            })

          true ->
            :ok
        end

        result

      _ ->
        {:cancel, :embed_missing}
    end
  end

  defp generate(embed, %{args: args} = job) do
    target = args["target"]

    provider =
      Application.get_env(
        :mave_core,
        :subtitle_translation_provider,
        MaveCore.Transcription.MistralTranslator
      )

    id = args["video_id"]

    with :enabled <- if(available?(embed.space), do: :enabled, else: :disabled),
         %Video{id: ^id} = video <- embed.asset.current_video,
         false <- target_exists?(id, target),
         {:ok, editor} <- Assets.load_subtitle_document(embed, args["source_id"]),
         true <-
           editor.language == Assets.subtitle_source_language(video) and
             Base.encode16(editor.revision) == args["revision"],
         {:ok, sdh} <- load_sdh(embed, args, editor.language),
         cues = translation_cues(editor, sdh),
         segments =
           Enum.map(cues, &%{start: &1.start_seconds, end: &1.end_seconds, text: &1.text}),
         {:ok, %{segments: translated}} <-
           provider.translate(%{segments: segments},
             vocabulary: args["subtitle_vocabulary"] || [],
             source_language: editor.language,
             target_language: target,
             usage_context: %{
               space_id: embed.space_id,
               video_id: id,
               step_id: "translate_subtitles"
             }
           ),
         :ok <- validate_translation(cues, translated),
         translations = Enum.zip_with(cues, translated, &{cue_key(&1), &2.text}) |> Map.new(),
         {:ok, body} <- render_translation(editor, translations),
         {:ok, sdh_body} <- render_translation(sdh, translations) do
      publish_translation(embed, video, editor, {sdh, body, sdh_body}, job)
    else
      :disabled ->
        {:cancel, :translation_disabled}

      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      {:error, {:mistral_translation_failed, status, _}} when is_integer(status) ->
        {:error, {:translation_http_error, status}}

      {:error, _} ->
        {:error, :translation_failed}

      _ ->
        {:cancel, :obsolete}
    end
  end

  # Cue IDs are local to a document. Share dialogue by timing and text while
  # preserving independently edited cues and each track's original VTT settings.
  defp cue_key(cue), do: {cue.start_seconds, cue.end_seconds, String.split(cue.text)}

  defp translation_cues(editor, nil), do: SubtitleDocument.cues(editor.document)

  defp translation_cues(editor, sdh) do
    (SubtitleDocument.cues(editor.document) ++ SubtitleDocument.cues(sdh.document))
    |> Enum.uniq_by(&cue_key/1)
    |> Enum.sort_by(& &1.start_seconds)
  end

  defp render_translation(nil, _), do: {:ok, nil}

  defp render_translation(editor, translations) do
    texts =
      Map.new(
        SubtitleDocument.cues(editor.document),
        &{&1.id, Map.fetch!(translations, cue_key(&1))}
      )

    SubtitleDocument.render_translation(editor.document, texts)
  end

  def validate_translation(cues, translated) when length(cues) == length(translated) do
    sentences =
      Enum.zip(cues, translated)
      |> Enum.filter(fn {cue, _} -> length(String.split(cue.text)) >= 4 end)

    copied =
      Enum.count(sentences, fn {cue, segment} ->
        String.split(cue.text) == String.split(segment.text)
      end)

    if length(sentences) >= 5 and copied * 10 >= length(sentences) * 9,
      do: {:error, :copied_source_text},
      else: :ok
  end

  def validate_translation(_, _), do: {:error, :incomplete_translation}

  defp target_exists?(video, target),
    do:
      Repo.exists?(
        from(s in Subtitle, where: s.video_id == ^video and not s.sdh and s.language == ^target)
      )

  defp observe(callback, args) do
    observer =
      Application.get_env(:mave_core, :subtitle_translation_publication) ||
        Application.get_env(:mave_core, :audio_description_publication)

    if observer && Code.ensure_loaded?(observer) &&
         function_exported?(observer, callback, length(args)),
       do: apply(observer, callback, args),
       else: :ok
  end

  defp checked_sdh_body(_, _, nil, _), do: {:ok, nil}

  defp checked_sdh_body(embed, args, sdh, body) do
    space = Repo.reload!(embed.space)
    id = sdh_source_id(space, args["video_id"], sdh.language, args["target"])

    if id == sdh.subtitle_id do
      with {:ok, current} <- Assets.load_subtitle_document(embed, id),
           true <- current.revision == sdh.revision do
        {:ok, body}
      end
    else
      {:ok, nil}
    end
  end

  defp publish_translation(embed, video, editor, {sdh, body, sdh_body}, %{args: args} = job) do
    target = args["target"]
    id = video.id

    Repo.transaction(fn ->
      Repo.one!(from(v in Video, where: v.id == ^id, lock: "FOR UPDATE"))
      if target_exists?(id, target), do: Repo.rollback(:obsolete)

      with {:ok, current} <- Assets.load_subtitle_document(embed, args["source_id"]),
           true <- current.revision == editor.revision and current.language == editor.language,
           {:ok, checked_body} <- checked_sdh_body(embed, args, sdh, sdh_body),
           {:ok, _} <-
             Assets.publish_translated_subtitles(embed, video, target, body, checked_body),
           :ok <- observe(:translation_published, [embed, job]) do
        :ok
      else
        false -> Repo.rollback(:obsolete)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, :obsolete} -> {:cancel, :obsolete}
      error -> error
    end
  end
end
