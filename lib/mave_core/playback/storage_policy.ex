defmodule MaveCore.Playback.StoragePolicy do
  @moduledoc false
  import Ecto.Query
  alias MaveCore.Embeds.Embed
  alias MaveCore.Media.Storage
  alias MaveCore.Repo
  alias MaveCore.Spaces.Space

  def apply_visibility(embed, visibility, backend) do
    with :ok <- write_policy(embed.space, {embed.id, visibility}, backend),
         :ok <- backend.purge(embed) do
      verify_origin(embed, visibility, backend)
    end
  end

  @doc false
  def sync_space_domain_cors(%Space{} = space, backend, opts \\ []) do
    # Access configuration changes must never republish protected media.
    Repo.transaction(fn ->
      space = Repo.one!(from(s in Space, where: s.id == ^space.id, lock: "FOR UPDATE"))

      # Storage failures are returned to callers, which may treat a sync as
      # best-effort. Rolling back here would also abort any enclosing transaction.
      if Repo.exists?(
           from(e in Embed,
             where:
               e.space_id == ^space.id and e.type == :video and is_nil(e.deleted_at) and
                 (e.playback_visibility == :private or e.playback_status != :public)
           )
         ) do
        write_policy(space, nil, backend) |> policy_sync_result()
      else
        sync_unprotected_space =
          Keyword.get(opts, :sync_unprotected_space, &Storage.sync_space_domain_cors/1)

        space |> Repo.preload(:domains) |> sync_unprotected_space.()
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def policy_sync_result(:ok), do: :ok
  def policy_sync_result({:error, reason}), do: {:error, {:playback_policy_sync_failed, reason}}

  @doc false
  def public_hashes(space, override \\ nil) do
    Repo.all(
      from(e in Embed,
        where: e.space_id == ^space.id and e.type == :video and is_nil(e.deleted_at),
        select: {e.id, e.hash, e.playback_visibility, e.playback_status}
      )
    )
    |> Enum.flat_map(fn
      {id, hash, visibility, status} ->
        public? =
          case override do
            {^id, requested} -> requested == :public
            _ -> visibility == :public and status == :public
          end

        if public?, do: [hash], else: []
    end)
  end

  defp write_policy(space, override, backend) do
    bucket = Storage.bucket_for_space(space.hash, space.region)

    with {:ok, policy} <- backend.policy_for(bucket, public_hashes(space, override), space.region),
         :ok <- Storage.put_bucket_policy_document(bucket, policy, space.region) do
      backend.put_cors(bucket, space.region)
    end
  end

  @doc false
  def verify_origin(embed, visibility, backend) do
    bucket = Storage.bucket_for_space(embed.space.hash, embed.space.region)
    path = embed.hash <> "/manifest.json"

    url = backend.object_url(bucket, path)

    with {:ok, _info} <- Storage.object_info(bucket, path, embed.space.region),
         {:ok, %{status: unsigned}} <- Req.head(url, retry: false, redirect: false) do
      if (visibility == :private and unsigned in [401, 403, 404]) or
           (visibility == :public and unsigned in 200..299),
         do: :ok,
         else: {:error, :playback_public_access_not_converged}
    else
      {:error, :not_found} ->
        # Empty embeds have no manifest to verify in either visibility state.
        if is_nil(Repo.preload(embed, :asset).asset.current_video_id),
          do: :ok,
          else: {:error, :playback_storage_verification_failed}

      _ ->
        {:error, :playback_storage_verification_failed}
    end
  end
end
