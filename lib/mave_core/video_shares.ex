defmodule MaveCore.VideoShares do
  @moduledoc """
  Optional, revocable watch pages. A link can grant playback of a private
  video without changing the credentials required by its regular embed.
  """
  import Ecto.Query
  alias MaveCore.{Accounts, EmbedId, Embeds, Playback, Repo, UsageLimits}
  alias MaveCore.Embeds.{Embed, SettingsSerializer}
  alias MaveCore.Spaces.{Events, Space}
  alias Plug.Crypto.KeyGenerator

  defmodule Share do
    @moduledoc false
    use MaveCore.Schema

    schema "video_shares" do
      belongs_to(:embed, MaveCore.Embeds.Embed)
      field(:password_hash, :binary, redact: true)
      timestamps()
    end
  end

  def origin do
    case Application.get_env(:mave_core, :video_share_url) ||
           System.get_env("MAVE_VIDEO_SHARE_URL") do
      url when is_binary(url) and url != "" ->
        URI.parse(String.trim_trailing(url, "/"))

      _ ->
        if Application.get_env(:mave_core, :dev_routes) do
          domain = Application.get_env(:mave_core, :domain, "http://localhost:4000")
          URI.parse("#{domain}/share")
        end
    end
  end

  def url(embed), do: "#{origin()}/#{SettingsSerializer.public_embed_id(embed.space, embed)}"

  def visible?(%Space{deleted_at: nil} = space),
    do: not is_nil(origin()) and space.hotlink_protection_enabled != true

  def visible?(_), do: false

  def access(space) do
    with :ok <- UsageLimits.can_share_video?(space) do
      cond do
        not visible?(space) -> {:error, :unavailable}
        space.public_sharing_enabled != true -> {:error, :disabled}
        true -> :ok
      end
    end
  end

  # Pausing a space leaves each link and its password intact.
  def set_enabled(%Space{id: id}, enabled) when is_boolean(enabled) do
    with %Space{deleted_at: nil} = space <- Repo.get(Space, id),
         true <- not enabled or (visible?(space) and UsageLimits.can_share_video?(space) == :ok),
         {:ok, updated} <-
           Repo.update(Ecto.Changeset.change(space, public_sharing_enabled: enabled)) do
      Events.broadcast_updated(id)
      {:ok, updated}
    else
      _ -> {:error, :unavailable}
    end
  end

  def shareable?(%Embed{asset: %{current_video: %{status: status}}} = embed),
    do: shareable?(embed, embed.space, status)

  def shareable?(_), do: false

  defp shareable?(
         %Embed{
           type: :video,
           archived: false,
           deleted_at: nil,
           playback_visibility: visibility,
           playback_status: visibility
         },
         %Space{} = space,
         status
       )
       when status in ["ready", "playable"] do
    visibility == :public or (visibility == :private and Playback.available?(space))
  end

  defp shareable?(_, _, _), do: false

  def available?(embed), do: shareable?(embed) and access(embed.space) == :ok

  def grant_ttl, do: 4 * 60 * 60

  def mode(%Share{password_hash: nil}), do: :public
  def mode(%Share{}), do: :password
  def mode(nil), do: nil

  def get(%Embed{id: id}), do: Repo.get_by(Share, embed_id: id)

  def lookup(id) do
    with {:ok, hashes} <- EmbedId.split(id),
         %Share{embed: embed} = share <- fetch_share(hashes),
         true <- available?(embed) do
      {:ok, embed, share}
    else
      _ -> :error
    end
  end

  # Start at the opt-in record. A missing link should not load video metadata.
  defp fetch_share(%{space_hash: space_hash, embed_hash: embed_hash}) do
    from([share, e, s, a, v] in shares(),
      left_join: settings in assoc(e, :settings),
      where: s.hash == ^space_hash and e.hash == ^embed_hash,
      preload: [embed: {e, space: s, settings: settings, asset: {a, current_video: v}}]
    )
    |> Repo.one()
  end

  # A link gets a new identity on every change. Recheck it and the current
  # sharing policy on media requests, without loading passwords or player settings.
  def playback_allowed?(share_id, %Embed{id: id, space_id: space_id}) do
    from([share, e, s, _a, v] in shares(),
      where: share.id == ^share_id and e.id == ^id and s.id == ^space_id,
      where: e.playback_visibility == :private,
      select: {e, s, v.status}
    )
    |> Repo.one()
    |> case do
      {embed, space, status} -> shareable?(embed, space, status) and access(space) == :ok
      nil -> false
    end
  end

  defp shares do
    from(share in Share,
      join: e in assoc(share, :embed),
      join: s in assoc(e, :space),
      join: a in assoc(e, :asset),
      join: v in assoc(a, :current_video),
      where: a.space_id == s.id
    )
  end

  def save(user, space, id, mode, password) do
    with {:ok, embed} <- authorized_embed(user, space, id),
         true <- available?(embed),
         {:ok, hash} <- password_hash(mode, password) do
      # Replacing the row identity invalidates grants even after a password reset.
      Repo.insert(%Share{embed_id: embed.id, password_hash: hash},
        conflict_target: :embed_id,
        on_conflict: {:replace, [:id, :password_hash, :updated_at]}
      )
    else
      {:error, :invalid_password} = error -> error
      _ -> {:error, :unavailable}
    end
  end

  def revoke(user, space, id) do
    with {:ok, embed} <- authorized_embed(user, space, id) do
      Repo.delete_all(from(s in Share, where: s.embed_id == ^embed.id))
      :ok
    end
  end

  defp authorized_embed(user, space, id) do
    if Accounts.can_access_space?(user, space),
      do: Embeds.resolve_dashboard_embed(space, id),
      else: {:error, :unavailable}
  end

  defp password_hash(:public, _), do: {:ok, nil}

  defp password_hash(:password, password)
       when is_binary(password) and byte_size(password) <= 512 do
    if String.trim(password) != "" do
      salt = :crypto.strong_rand_bytes(16)
      {:ok, salt <> derive(password, salt)}
    else
      {:error, :invalid_password}
    end
  end

  defp password_hash(_, _), do: {:error, :invalid_password}

  def verify(%Share{password_hash: <<salt::binary-size(16), hash::binary-size(32)>>}, password)
      when is_binary(password) and byte_size(password) in 1..512 do
    Plug.Crypto.secure_compare(derive(password, salt), hash)
  end

  def verify(_, _), do: false

  defp derive(password, salt) do
    KeyGenerator.generate(password, salt,
      digest: :sha256,
      iterations: 600_000,
      length: 32
    )
  end
end
