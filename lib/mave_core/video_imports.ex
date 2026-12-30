defmodule MaveCore.VideoImports do
  @moduledoc """
  Moves a library from another video platform into a space.

  An import first lists the remote library so its owner can review it, then
  copies a few videos at a time. Every item keeps its original address, which
  makes the result a map from old embeds to new ones.
  """

  import Ecto.Query

  alias MaveCore.Accounts.User
  alias MaveCore.Assets
  alias MaveCore.Ecto.LegacyShortUUID
  alias MaveCore.Embeds
  alias MaveCore.Embeds.Embed
  alias MaveCore.Flow.Run
  alias MaveCore.Languages
  alias MaveCore.Playback
  alias MaveCore.PublicApi
  alias MaveCore.Repo
  alias MaveCore.Spaces.Space
  alias MaveCore.UsageLimits
  alias MaveCore.VideoImports.{Import, Item, Vimeo}
  alias MaveCore.Workers.VideoImportWorker

  # Provider file addresses expire, so only a few videos wait for processing.
  @max_in_flight 5
  @max_folder_depth 10
  @abandoned_after 30 * 24 * 60 * 60
  @token_salt "video import access token"

  defdelegate enabled?, to: Vimeo, as: :configured?

  # Import lifecycle

  @doc "The import to show for a space: the active one, otherwise the most recent."
  def current(%Space{id: space_id}) do
    from(i in Import, where: i.space_id == ^space_id, order_by: [desc: i.inserted_at], limit: 1)
    |> Repo.one()
  end

  def get(%Space{id: space_id}, id), do: Repo.get_by(Import, id: id, space_id: space_id)

  def active?(%Import{status: status}), do: status in Import.active_statuses()
  def active?(_import), do: false

  @doc """
  Starts listing a connected account, or gives a paused import a fresh token.
  """
  def connect(%Space{} = space, %User{} = user, connection) do
    case active_import(space) do
      nil -> create(space, user, connection)
      %Import{} = import -> reconnect(import, connection)
    end
  end

  @doc "Starts copying a reviewed import, or continues a paused one."
  def start(%Import{} = import) do
    # A missing token needs a new connection, not another attempt.
    from(i in Import,
      where: i.id == ^import.id and i.status in [:ready, :paused] and not is_nil(i.access_token)
    )
    |> transition(status: :running, reason: nil)
    |> case do
      {:ok, import} -> enqueue(import, "copy")
      error -> error
    end
  end

  @doc """
  Disconnects the account and leaves out everything that has not been copied.

  Videos that already reached this installation finish processing.
  """
  def stop(%Import{} = import) do
    result =
      from(i in Import, where: i.id == ^import.id and i.status in ^Import.active_statuses())
      |> transition(status: :cancelled, reason: nil, access_token: nil)

    with {:ok, stopped} <- result do
      revoke(import)
      update_items(stopped, [:pending], status: :skipped, reason: "stopped")
      broadcast(stopped)
      {:ok, stopped}
    end
  end

  # Review and progress

  @doc "Counts items by status and by reason."
  def summary(%Import{id: id} = import) do
    counts =
      from(i in Item,
        where: i.video_import_id == ^id,
        group_by: [i.status, i.reason],
        select: {i.status, i.reason, count()}
      )
      |> Repo.all()

    by_status = fn status ->
      for {^status, _reason, n} <- counts, reduce: 0, do: (acc -> acc + n)
    end

    restricted =
      from(i in Item,
        where: i.video_import_id == ^id and i.domain_restricted and i.status != :skipped
      )

    folders =
      from(i in Item,
        where: i.video_import_id == ^id and not is_nil(i.folder_id) and i.status != :skipped,
        select: count(i.folder_id, :distinct)
      )

    %{
      total: counts |> Enum.map(&elem(&1, 2)) |> Enum.sum(),
      pending: by_status.(:pending),
      processing: by_status.(:processing),
      completed: by_status.(:completed),
      skipped: by_status.(:skipped),
      failed: by_status.(:failed),
      reasons:
        for(
          {status, reason, n} <- counts,
          reason && status in [:skipped, :failed],
          do: {reason, n}
        ),
      domain_restricted: Repo.aggregate(restricted, :count),
      folders: Repo.one(folders),
      active?: active?(import)
    }
  end

  @doc "Items for the review list. Those that need attention come first."
  def list_items(%Import{id: id}, opts \\ []) do
    from(i in Item,
      where: i.video_import_id == ^id,
      order_by: [
        asc:
          fragment(
            "case ? when 'failed' then 0 when 'processing' then 1 when 'skipped' then 2 when 'pending' then 3 else 4 end",
            i.status
          ),
        desc: i.position
      ],
      limit: ^Keyword.get(opts, :limit, 50),
      preload: :embed
    )
    |> Repo.all()
  end

  @doc "Every item in provider order, with the embed that replaces it."
  def report(%Import{id: id}) do
    from(i in Item,
      where: i.video_import_id == ^id,
      left_join: e in assoc(i, :embed),
      on: is_nil(e.deleted_at),
      order_by: [desc: i.position],
      preload: [embed: e]
    )
    |> Repo.all()
  end

  def subscribe(%Space{id: id}), do: Phoenix.PubSub.subscribe(MaveCore.PubSub, topic(id))

  # Worker steps

  @doc false
  def list_library(import_id) do
    with %Import{status: :scanning} = import <- Repo.get(Import, import_id),
         {:ok, token} <- token(import),
         {:ok, folders} <- Vimeo.list_folders(token),
         :ok <- list_videos(import, token, 1) do
      from(i in Import, where: i.id == ^import.id and i.status == :scanning)
      |> transition(status: :ready, folders: keep_known_folders(import, folders))

      :ok
    else
      {:error, reason} -> interrupted(import_id, reason)
      # Stopped or already listed.
      _other -> :ok
    end
  end

  @doc false
  def copy_next(import_id) do
    case Repo.get(Import, import_id) do
      %Import{status: status} = import when status in [:running, :paused, :cancelled] ->
        import = Repo.preload(import, :space)
        refresh_processing(import)
        result = if status == :running, do: copy_pending(import), else: :ok
        broadcast(import)
        next_step(import, result)

      _other ->
        :ok
    end
  end

  defp next_step(import, result) do
    remaining = summary(import)

    cond do
      match?({:wait, _seconds}, result) ->
        result

      remaining.processing > 0 ->
        {:wait, 15}

      remaining.pending == 0 ->
        complete(import)

      true ->
        # Either paused, or every slot was freed by items that could not be copied.
        if Repo.get(Import, import.id).status == :running, do: {:wait, 1}, else: :ok
    end
  end

  defp complete(import) do
    from(i in Import, where: i.id == ^import.id and i.status in [:running, :paused])
    |> transition(status: :completed, reason: nil, access_token: nil)
    |> case do
      {:ok, _import} -> revoke(import)
      _stopped -> :ok
    end

    :ok
  end

  @doc "Disconnects an account whose import was never finished."
  def expire(import_id) do
    case Repo.get(Import, import_id) do
      %Import{status: status} when status in [:scanning, :running] ->
        {:wait, 24 * 60 * 60}

      %Import{status: status} = import when status in [:ready, :paused] ->
        _ = stop(import)
        :ok

      _finished ->
        :ok
    end
  end

  # Listing

  defp list_videos(import, token, page) do
    with {:ok, videos, more?} <- Vimeo.list_videos(token, page) do
      insert_items(import, videos, page)
      broadcast(import)
      if more?, do: list_videos(import, token, page + 1), else: :ok
    end
  end

  defp insert_items(import, videos, page) do
    import = Repo.preload(import, :space)
    known = already_imported(import, Enum.map(videos, & &1.id))
    now = DateTime.utc_now()

    rows =
      videos
      |> Enum.with_index(page * 1000)
      |> Enum.map(fn {video, position} ->
        {status, reason} = initial_status(import.space, video, known)

        %{
          id: LegacyShortUUID.autogenerate(),
          video_import_id: import.id,
          embed_id: known[video.id],
          external_id: video.id,
          external_url: video.url,
          external_embed_url: video.embed_url,
          folder_id: video.folder_id,
          title: video.title,
          position: position,
          status: status,
          reason: reason,
          domain_restricted: video.domain_restricted,
          subtitles: %{},
          inserted_at: now,
          updated_at: now
        }
      end)

    Repo.insert_all(Item, rows,
      on_conflict: :nothing,
      conflict_target: [:video_import_id, :external_id]
    )
  end

  defp initial_status(space, video, known) do
    cond do
      is_map_key(known, video.id) -> {:skipped, "already_imported"}
      reason = blocked(space, video) -> {:skipped, reason}
      true -> {:pending, nil}
    end
  end

  # A second import picks up what is new or failed before, without duplicates.
  defp already_imported(import, external_ids) do
    from(i in Item,
      join: v in assoc(i, :video_import),
      join: e in assoc(i, :embed),
      where: v.space_id == ^import.space_id and v.provider == ^import.provider,
      where: v.id != ^import.id and i.external_id in ^external_ids,
      where: i.status in [:processing, :completed] and is_nil(e.deleted_at),
      select: {i.external_id, i.embed_id}
    )
    |> Repo.all()
    |> Map.new()
  end

  defp blocked(space, video) do
    cond do
      not video.available -> "not_ready"
      is_nil(video.file) -> "no_file"
      visibility(space, video) == :unavailable -> "private"
      true -> nil
    end
  end

  # A video that was private must never become watchable by anyone with its ID.
  defp visibility(_space, %{shareable: true}), do: :public

  defp visibility(space, _video),
    do: if(Playback.available?(space), do: :private, else: :unavailable)

  defp keep_known_folders(import, folders) do
    known =
      from(i in Import,
        where: i.space_id == ^import.space_id and i.provider == ^import.provider,
        where: i.id != ^import.id,
        order_by: [asc: i.inserted_at],
        select: i.folders
      )
      |> Repo.all()
      |> Enum.reduce(%{}, &Map.merge(&2, &1))

    Map.new(folders, fn {id, folder} ->
      {id, Map.put(folder, "embed_id", get_in(known, [id, "embed_id"]))}
    end)
  end

  # Copying

  defp copy_pending(import) do
    in_flight = count_items(import, :processing)

    from(i in Item,
      where: i.video_import_id == ^import.id and i.status == :pending,
      order_by: [asc: i.position],
      limit: ^max(@max_in_flight - in_flight, 0)
    )
    |> Repo.all()
    |> Enum.reduce_while(:ok, fn item, :ok ->
      # Stopping and pausing take effect between videos.
      case Repo.get(Import, import.id) do
        %Import{status: :running} = current -> copy_item(%{current | space: import.space}, item)
        _stopped -> {:halt, :ok}
      end
    end)
  end

  defp copy_item(import, item) do
    with {:ok, token} <- token(import),
         {:ok, video} <- Vimeo.get_video(token, item.external_id),
         :ok <- check_blocked(import.space, video),
         :ok <- UsageLimits.can_upload_file?(import.space, video.file.size),
         {:ok, subtitles} <- Vimeo.subtitles(token, item.external_id, &language/1),
         {:ok, url} <- Vimeo.resolve_file(video.file.url),
         {:ok, embed} <- create_embed(import, item, video, subtitles),
         :ok <- start_processing(import.space, embed, video, url, subtitles) do
      {:cont, :ok}
    else
      {:error, reason} -> copy_failed(import, item, reason)
    end
  end

  defp check_blocked(space, video) do
    case blocked(space, video) do
      nil -> :ok
      reason -> {:error, {:skip, reason}}
    end
  end

  # The item must point at its embed as soon as the embed exists. Otherwise an
  # interrupted job would create a second one.
  defp create_embed(import, item, video, subtitles) do
    Repo.transaction(fn ->
      with {:ok, folder_id} <- folder_embed_id(import, video.folder_id),
           {:ok, embed} <-
             Embeds.create_video_embed(import.space, %{
               name: title(video),
               visibility: visibility(import.space, video),
               parent_folder_id: folder_id
             }) do
        update_item(item,
          status: :processing,
          reason: nil,
          embed_id: embed.id,
          title: video.title,
          subtitles: subtitles
        )

        embed
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp start_processing(space, embed, video, url, subtitles) do
    # Generated subtitles would compete with the ones the owner already made.
    space = if subtitles == %{}, do: space, else: %{space | automatic_subtitles_enabled: false}

    # Uploads derive the video name from a file name, so protect dots in titles.
    params = %{"name" => title(video) <> ".mp4", "content_type" => video.file.content_type}

    case PublicApi.start_input_url_upload(space, embed, url, params) do
      :ok -> :ok
      {:error, reason} -> {:error, {:processing, reason}}
    end
  end

  defp title(%{title: title}) when is_binary(title) and title != "",
    do: String.slice(title, 0, 200)

  defp title(_video), do: "Untitled"

  defp copy_failed(_import, item, {:skip, reason}) do
    update_item(item, status: :skipped, reason: reason)
    {:cont, :ok}
  end

  defp copy_failed(_import, item, :not_found) do
    update_item(item, status: :skipped, reason: "removed")
    {:cont, :ok}
  end

  defp copy_failed(_import, item, :upload_file_size_limit_exceeded) do
    update_item(item, status: :skipped, reason: "too_large")
    {:cont, :ok}
  end

  defp copy_failed(_import, _item, {:rate_limited, seconds}), do: {:halt, {:wait, seconds}}

  defp copy_failed(import, _item, reason) when reason in [:unauthorized, :missing_token] do
    pause(import, "reconnect")
    {:halt, :ok}
  end

  defp copy_failed(_import, item, {tag, _reason}) when tag in [:unavailable, :processing] do
    update_item(item, status: :failed, reason: "unavailable")
    {:cont, :ok}
  end

  # Anything else is a host policy that refuses more videos in this space.
  defp copy_failed(import, _item, reason) do
    pause(import, if(is_atom(reason), do: Atom.to_string(reason), else: "limit"))
    {:halt, :ok}
  end

  # Folders

  defp folder_embed_id(import, folder_id, depth \\ 0)
  defp folder_embed_id(_import, nil, _depth), do: {:ok, nil}
  defp folder_embed_id(_import, _folder_id, depth) when depth > @max_folder_depth, do: {:ok, nil}

  defp folder_embed_id(import, folder_id, depth) do
    # Parents created below are stored on the import, so read its current state.
    case Repo.get!(Import, import.id).folders[folder_id] do
      nil -> {:ok, nil}
      folder -> existing_folder(import, folder) || create_folder(import, folder_id, folder, depth)
    end
  end

  defp existing_folder(import, %{"embed_id" => id}) when is_binary(id) do
    query =
      from(e in Embed,
        where: e.id == ^id and e.space_id == ^import.space_id,
        where: e.type == :collection and is_nil(e.deleted_at)
      )

    if Repo.exists?(query), do: {:ok, id}
  end

  defp existing_folder(_import, _folder), do: nil

  defp create_folder(import, folder_id, folder, depth) do
    with {:ok, parent_id} <- folder_embed_id(import, folder["parent_id"], depth + 1),
         {:ok, embed} <-
           Embeds.create_folder_embed(import.space, %{
             name: folder["name"],
             parent_folder_id: parent_id
           }) do
      current = Repo.get!(Import, import.id)
      folders = Map.put(current.folders, folder_id, Map.put(folder, "embed_id", embed.id))
      current |> Ecto.Changeset.change(folders: folders) |> Repo.update!()
      {:ok, embed.id}
    end
  end

  # Processing

  defp refresh_processing(import) do
    from(i in Item,
      where: i.video_import_id == ^import.id and i.status == :processing,
      preload: :embed
    )
    |> Repo.all()
    |> Enum.each(&refresh_item(import.space, &1))
  end

  defp refresh_item(_space, %Item{embed: embed} = item)
       when is_nil(embed) or not is_nil(embed.deleted_at),
       do: update_item(item, status: :skipped, reason: "deleted", subtitles: %{})

  defp refresh_item(space, item) do
    case Embeds.latest_flow_run(space.hash, item.embed.hash) do
      %Run{status: "succeeded"} ->
        reason = if store_subtitles(item) == :ok, do: nil, else: "subtitles"
        update_item(item, status: :completed, reason: reason, subtitles: %{})

      %Run{status: status} when status in ["queued", "running"] ->
        :ok

      # Failed, cancelled, or interrupted before processing could start.
      _run ->
        update_item(item, status: :failed, reason: "processing", subtitles: %{})
    end
  end

  defp store_subtitles(%Item{embed: embed, subtitles: subtitles}) do
    results =
      for {language, body} <- subtitles, do: Assets.ingest_subtitle_body(embed, language, body)

    if Enum.all?(results, &match?({:ok, _subtitle}, &1)), do: :ok, else: :error
  end

  defp language(code), do: Languages.normalize_media_language(code)

  # Storage

  defp create(space, user, connection) do
    %Import{
      space_id: space.id,
      user_id: user.id,
      provider: :vimeo,
      status: :scanning,
      account_id: connection.account_id,
      account_name: connection.account_name,
      access_token: encrypt(connection.access_token)
    }
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint(:space_id, name: :video_imports_active_space_index)
    |> Repo.insert()
    |> case do
      {:ok, import} ->
        enqueue(import, "expire", schedule_in: @abandoned_after)
        enqueue(import, "list")

      {:error, _changeset} ->
        {:error, :import_active}
    end
  end

  defp reconnect(%Import{account_id: id} = import, %{account_id: id} = connection) do
    from(i in Import, where: i.id == ^import.id and i.status in ^Import.active_statuses())
    |> transition(
      access_token: encrypt(connection.access_token),
      account_name: connection.account_name
    )
    |> case do
      {:ok, %Import{status: :paused} = import} -> start(import)
      {:ok, %Import{status: :scanning} = import} -> enqueue(import, "list")
      result -> result
    end
  end

  defp reconnect(_import, _connection), do: {:error, :different_account}

  defp active_import(space) do
    from(i in Import, where: i.space_id == ^space.id and i.status in ^Import.active_statuses())
    |> Repo.one()
  end

  defp interrupted(_import_id, {:rate_limited, seconds}), do: {:wait, seconds}

  defp interrupted(import_id, reason) when reason in [:unauthorized, :missing_token] do
    from(i in Import, where: i.id == ^import_id and i.status == :scanning)
    |> transition(status: :failed, reason: "reconnect", access_token: nil)

    :ok
  end

  defp interrupted(_import_id, reason), do: {:error, reason}

  @doc false
  def list_failed(import_id) do
    from(i in Import, where: i.id == ^import_id and i.status == :scanning)
    |> transition(status: :failed, reason: "unavailable", access_token: nil)
  end

  @doc false
  def interrupt(import_id), do: pause(%Import{id: import_id}, "interrupted")

  defp pause(import, reason) do
    from(i in Import, where: i.id == ^import.id and i.status == :running)
    |> transition(status: :paused, reason: reason)
  end

  # Conditional updates keep a stop that arrives during a job from being undone.
  defp transition(query, changes) do
    changes = Keyword.put(changes, :updated_at, DateTime.utc_now())

    case Repo.update_all(select(query, [i], i), set: changes) do
      {1, [import]} ->
        broadcast(import)
        {:ok, import}

      {0, _none} ->
        {:error, :not_available}
    end
  end

  defp enqueue(import, step, opts \\ []) do
    job = VideoImportWorker.new(%{"import_id" => import.id, "step" => step}, opts)

    with {:ok, _job} <- Oban.insert(job),
         do: {:ok, Repo.get(Import, import.id)}
  end

  defp update_item(item, changes), do: item |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp update_items(import, statuses, changes) do
    from(i in Item, where: i.video_import_id == ^import.id and i.status in ^statuses)
    |> Repo.update_all(set: Keyword.put(changes, :updated_at, DateTime.utc_now()))
  end

  defp count_items(import, status) do
    from(i in Item, where: i.video_import_id == ^import.id and i.status == ^status)
    |> Repo.aggregate(:count)
  end

  defp revoke(import) do
    with {:ok, token} <- token(import), do: Vimeo.disconnect(token)
    :ok
  end

  defp encrypt(token), do: Phoenix.Token.encrypt(MaveCoreWeb.Endpoint, @token_salt, token)

  defp token(%Import{access_token: encrypted}) when is_binary(encrypted) do
    case Phoenix.Token.decrypt(MaveCoreWeb.Endpoint, @token_salt, encrypted, max_age: :infinity) do
      {:ok, token} -> {:ok, token}
      {:error, _reason} -> {:error, :missing_token}
    end
  end

  defp token(_import), do: {:error, :missing_token}

  defp broadcast(import) do
    Phoenix.PubSub.broadcast(
      MaveCore.PubSub,
      topic(import.space_id),
      {:video_import_updated, import.id}
    )
  end

  defp topic(space_id), do: "video_imports:#{space_id}"
end
