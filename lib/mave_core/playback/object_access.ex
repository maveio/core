defmodule MaveCore.Playback.ObjectAccess do
  @moduledoc false

  import Ecto.Query

  alias MaveCore.Embeds.Embed
  alias MaveCore.Media.Storage
  alias MaveCore.Repo
  alias MaveCore.SharedStorageSpace
  alias MaveCore.Spaces.Space
  alias MaveCore.StorageProfiles

  def enabled?(bucket, profile), do: is_binary(space_hash(bucket, profile))

  def managed_key?(bucket, key, profile) do
    enabled?(bucket, profile) and not String.starts_with?(key, "themes/")
  end

  # Direct uploads always get a private ACL. Only the application can promote
  # an object after the write succeeds and the current visibility is known.
  def publish(bucket, keys, profile) do
    case space_hash(bucket, profile) do
      nil ->
        :ok

      hash ->
        keys = Enum.reject(keys, &String.starts_with?(&1, "themes/"))

        if keys == [] do
          :ok
        else
          publish_for_space(bucket, keys, StorageProfiles.resolve(profile), hash)
        end
    end
  end

  defp publish_for_space(bucket, keys, profile, hash) do
    Repo.transaction(fn ->
      space_id =
        Repo.one(
          from(s in Space,
            where: s.hash == ^hash and s.region == ^profile and is_nil(s.deleted_at),
            lock: "FOR SHARE",
            select: s.id
          )
        )

      if space_id do
        public_keys = public_keys(space_id, keys)

        case Storage.set_objects_visibility(bucket, public_keys, "public", profile) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end
      end

      :ok
    end)
    |> case do
      {:ok, :ok} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp public_keys(space_id, keys) do
    keys_by_hash = Enum.group_by(keys, &hd(String.split(&1, "/", parts: 2)))
    hashes = Map.keys(keys_by_hash)

    Repo.all(
      from(e in Embed,
        where: e.space_id == ^space_id and e.hash in ^hashes and is_nil(e.deleted_at),
        select: {e.hash, e.playback_visibility, e.playback_status}
      )
    )
    |> Enum.flat_map(fn
      {hash, :public, :public} ->
        Map.fetch!(keys_by_hash, hash)

      {hash, _visibility, _status} ->
        Enum.filter(Map.fetch!(keys_by_hash, hash), &(&1 == hash <> "/player.html"))
    end)
  end

  defp space_hash(bucket, profile) when is_binary(profile) or is_atom(profile) do
    spaces = Application.get_env(:mave_core, :object_acl_playback_spaces, [])
    profiles = Application.get_env(:mave_core, :object_acl_playback_profiles, [])

    if spaces != [] or profiles != [] do
      configured_space_hash(bucket, StorageProfiles.resolve(profile), spaces, profiles)
    end
  end

  defp space_hash(_bucket, _profile), do: nil

  defp configured_space_hash(bucket, profile, spaces, profiles) do
    prefix = Storage.bucket_for_space("", profile)
    hash = String.replace_prefix(bucket, prefix, "")

    if hash != bucket and String.match?(hash, ~r/\A[a-z0-9]{5}\z/) and
         not SharedStorageSpace.hash?(hash) and
         hash not in Application.get_env(:mave_core, :object_acl_playback_excluded_spaces, []) and
         (hash in spaces or profile in profiles),
       do: hash
  end
end
