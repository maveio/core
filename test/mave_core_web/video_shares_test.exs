defmodule MaveCoreWeb.VideoSharesTest do
  use MaveCore.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  alias MaveCore.{Accounts, Playback, VideoShares}
  alias MaveCore.Assets.{Asset, Rendition, Video}
  alias MaveCore.Embeds.{Embed, EmbedSettings}
  alias MaveCore.Workers.PlaybackVisibilityWorker

  @endpoint MaveCoreWeb.Endpoint
  @base "https://watch.example.test"
  @path "/demo1Spectrum01"
  @media "/api/v1/playback/media" <> @path

  defmodule Adapter do
    def available?(_space), do: true
    def apply_visibility(_embed, _visibility), do: :ok
    def object_info(_bucket, _path, _region), do: {:ok, %{size_bytes: 64}}
    def get(_bucket, _path, _region), do: {:ok, "#EXTM3U\nhd/playlist.m3u8\n"}
  end

  setup do
    configure(:video_share_url, @base)
    configure(:usage_limits_backend, nil)
    configure(:playback_adapter, Adapter)
    configure(:playback_storage_adapter, Adapter)

    {:ok, user} = Accounts.create_user("demo-watch@example.com", %{skip_email_validation: true})

    space =
      user.current_space_membership.space
      |> change(hash: "demo1", hotlink_protection_enabled: false, public_sharing_enabled: true)
      |> Repo.update!()

    asset = Repo.insert!(%Asset{space_id: space.id, name: "A & B"})

    video =
      Repo.insert!(%Video{
        asset_id: asset.id,
        status: "ready",
        file_name: "test.mp4",
        max_width: 1280,
        max_height: 720,
        duration: 12.0,
        aspect_ratio: "16/9"
      })

    Repo.update!(change(asset, current_video_id: video.id))
    embed = Repo.insert!(%Embed{space_id: space.id, asset_id: asset.id, hash: "Spectrum01"})
    %{space: space, user: user, embed: embed, video: video}
  end

  test "link previews skip the opening frame unless a poster was chosen", ctx do
    assert {:ok, _} = save(ctx, :public)
    assert og_image() =~ "Spectrum01/thumbnail.jpg"

    insert_rendition(ctx.video, :video, :hls)
    assert og_image() =~ "/demo1Spectrum01.jpg?time=5&width=1280"

    Repo.update!(change(ctx.video, duration: 3.0))
    assert og_image() =~ "/demo1Spectrum01.jpg?time=1.5&width=1280"

    settings =
      Repo.insert!(%EmbedSettings{
        space_id: ctx.space.id,
        poster: :timecode,
        poster_time_seconds: 8.0
      })

    embed = Repo.update!(change(ctx.embed, embed_settings_id: settings.id))
    assert og_image() =~ "Spectrum01/thumbnail.jpg"

    Repo.update!(change(embed, embed_settings_id: nil))
    assert og_image() =~ "/demo1Spectrum01.jpg"

    insert_rendition(ctx.video, :custom_thumbnail, :jpg)
    assert og_image() =~ "Spectrum01/thumbnail.jpg"
  end

  test "links are opt-in, host scoped and revocable", ctx do
    assert response(watch(), 404)
    assert response(get(build_conn(), @base <> "/login"), 404)
    assert {:ok, _} = save(ctx, :public)
    conn = watch()
    html = html_response(conn, 200)
    assert html =~ ~s(embed="demo1Spectrum01")
    assert html =~ "</mave-player>"
    refute html =~ ~s( token=")
    assert html =~ "aspect-ratio: 16 / 9;"
    assert html =~ "background: center / contain no-repeat url("
    assert html =~ "Spectrum01/thumbnail.jpg"
    refute html =~ "Loading player"
    assert html =~ "A &amp; B"
    assert html =~ "og:image"
    assert get_resp_header(conn, "x-robots-tag") == ["noindex, nofollow"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert :ok = VideoShares.revoke(ctx.user, ctx.space, ctx.embed.id)
    assert response(watch(), 404)
    assert {:ok, _} = save(ctx, :public)
    assert html_response(watch(), 200) =~ "<mave-player"
  end

  test "password gates metadata and player, grants expire on password change or removal", ctx do
    assert {:error, :invalid_password} = save(ctx, :password, "")
    assert {:error, :invalid_password} = save(ctx, :password, "  ")
    assert {:ok, first} = save(ctx, :password, "sample password")
    assert {:ok, second} = save(ctx, :password, "sample password")
    refute first.password_hash == second.password_hash
    assert :nomatch = :binary.match(VideoShares.get(ctx.embed).password_hash, "sample password")
    conn = watch()
    html = html_response(conn, 200)
    refute html =~ "<mave-player"
    refute html =~ "og:image"
    refute html =~ "A &amp; B"
    refute html =~ "sample password"
    assert html_response(unlock(conn, "incorrect"), 403) =~ "Incorrect password"
    granted = unlock(conn, "sample password")
    assert redirected_to(granted, 303) == @path
    assert html_response(watch(recycle(granted)), 200) =~ "<mave-player"
    assert {:ok, _} = save(ctx, :password, "updated password")
    refute html_response(watch(recycle(granted)), 200) =~ "<mave-player"
    assert :ok = VideoShares.revoke(ctx.user, ctx.space, ctx.embed.id)
    assert response(watch(recycle(granted)), 404)
  end

  test "pausing the space preserves a short password and the existing link", ctx do
    assert {:ok, share} = save(ctx, :password, "1234")
    assert {:ok, _} = VideoShares.set_enabled(ctx.space, false)
    assert response(watch(), 404)
    assert {:error, :unavailable} = save(ctx, :public)
    assert {:ok, _} = VideoShares.set_enabled(ctx.space, true)
    assert VideoShares.get(ctx.embed).id == share.id
    assert redirected_to(unlock(watch(), "1234"), 303) == @path
  end

  test "a viewer grant only works for its own link", ctx do
    assert {:ok, _} = save(ctx, :password, "sample password")

    other =
      Repo.insert!(%Embed{
        space_id: ctx.space.id,
        asset_id: ctx.embed.asset_id,
        hash: "Spectrum02"
      })

    assert {:ok, _} = save(%{ctx | embed: other}, :password, "sample password")
    granted = unlock(watch(), "sample password")
    other_page = get(recycle(granted), @base <> "/demo1Spectrum02")
    assert html_response(other_page, 200) =~ "Password protected"
    refute other_page.resp_body =~ "<mave-player"
  end

  test "a shared video keeps its link while embedded playback becomes private", ctx do
    assert {:ok, link} = save(ctx, :public)
    change_visibility(ctx.embed, :private)
    assert VideoShares.get(ctx.embed).id == link.id

    conn = watch()
    token = watch_token(conn)
    refute conn.resp_body =~ "og:image"
    refute conn.resp_body =~ "/thumbnail.jpg"
    refute conn.resp_body =~ "?token="
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "referrer-policy") == ["no-referrer"]
    assert {:ok, expires} = Playback.authorize(token, ctx.embed)
    assert (expires - System.system_time(:second)) in 1..14_400
    assert media(nil).status == 401
    assert media(token).status == 200
    assert media(token).resp_body =~ "hd/playlist.m3u8?token="

    change_visibility(ctx.embed, :public)
    refute html_response(watch(), 200) =~ ~s( token=")
    assert media(token).status == 401
  end

  test "a private link needs an explicit grant and cannot authorize another video", ctx do
    make_private(ctx.embed)
    assert response(watch(), 404)
    assert {:ok, _} = save(ctx, :public)
    token = watch_token(watch())

    other =
      Repo.insert!(%Embed{
        space_id: ctx.space.id,
        asset_id: ctx.embed.asset_id,
        hash: "Spectrum02"
      })
      |> make_private()

    assert {:ok, _} = save(%{ctx | embed: other}, :public)
    assert {:error, :unauthorized} = Playback.authorize(token, other)
    assert {:error, :unauthorized} = Playback.authorize(token, %{ctx.embed | space_id: other.id})
    assert media(token <> "changed").status == 401
    assert :ok = VideoShares.revoke(ctx.user, ctx.space, ctx.embed.id)
    assert media(token).status == 401
    assert response(watch(), 404)
    assert {:ok, _} = save(ctx, :public)
    assert media(token).status == 401
    assert media(watch_token(watch())).status == 200
  end

  test "private playback starts after unlocking and ends on a password change", ctx do
    make_private(ctx.embed)
    assert {:ok, _} = save(ctx, :public)
    old = watch_token(watch())
    assert {:ok, _} = save(ctx, :password, "first")
    assert media(old).status == 401

    prompt = watch()

    for conn <- [prompt, unlock(prompt, "wrong")] do
      refute conn.resp_body =~ ~s( token=")
      refute conn.resp_body =~ "A &amp; B"
      refute conn.resp_body =~ "data-watch-player"
    end

    grant = unlock(prompt, "first")
    assert redirected_to(grant, 303) == @path
    page = watch(recycle(grant))
    token = watch_token(page)
    refute page.resp_body =~ "og:"
    assert media(token).status == 200
    assert {:ok, _} = save(ctx, :password, "second")
    assert media(token).status == 401
    refute watch(recycle(grant)).resp_body =~ "data-watch-player"
    new_grant = unlock(watch(), "second")
    assert media(watch_token(watch(recycle(new_grant)))).status == 200
  end

  test "reloading a password link cannot extend playback beyond the original grant", ctx do
    make_private(ctx.embed)
    assert {:ok, share} = save(ctx, :password, "first")
    deadline = System.system_time(:second) + 60

    conn =
      build_conn()
      |> Map.put(:secret_key_base, @endpoint.config(:secret_key_base))
      |> put_resp_cookie("_watch_access", {share.id, deadline}, sign: true, max_age: 60)

    page = watch(recycle(conn))
    assert {:ok, ^deadline} = Playback.authorize(watch_token(page), ctx.embed)

    expired =
      build_conn()
      |> Map.put(:secret_key_base, @endpoint.config(:secret_key_base))
      |> put_resp_cookie("_watch_access", {share.id, deadline - 120}, sign: true, max_age: 60)

    refute watch(recycle(expired)).resp_body =~ "data-watch-player"
  end

  test "private audio uses the same grants and enforces current sharing restrictions", ctx do
    Repo.update!(change(ctx.video, max_width: 0, max_height: 0))
    private = make_private(ctx.embed)
    assert {:ok, _} = save(ctx, :public)
    conn = watch()
    assert conn.resp_body =~ "<mave-audio"
    token = watch_token(conn)
    assert media(token).status == 200
    assert {:ok, _} = VideoShares.set_enabled(ctx.space, false)
    assert media(token).status == 401
    assert response(watch(), 404)
    assert {:ok, _} = VideoShares.set_enabled(ctx.space, true)
    assert media(token).status == 200

    for attrs <- [[archived: true], [playback_status: :publishing]] do
      updated = Repo.update!(change(private, attrs))
      assert response(watch(), 404)
      assert media(token).status == 401
      Repo.update!(change(updated, Map.take(private, Keyword.keys(attrs))))
    end

    Repo.update!(change(ctx.space, hotlink_protection_enabled: true))
    assert response(watch(), 404)
    assert media(token).status == 401
  end

  test "private playback requires an available adapter", ctx do
    make_private(ctx.embed)
    assert {:ok, _} = save(ctx, :public)
    token = watch_token(watch())
    Application.delete_env(:mave_core, :playback_adapter)
    assert response(watch(), 404)
    assert media(token).status == 401
    assert {:error, :unavailable} = save(ctx, :public)
  end

  test "blocked spaces and pending, inconsistent or archived videos cannot be shared", ctx do
    assert {:ok, _} = save(ctx, :public)

    for attrs <- [
          [playback_status: :protecting],
          [playback_visibility: :private],
          [archived: true],
          [deleted_at: DateTime.utc_now()]
        ] do
      updated = Repo.update!(change(ctx.embed, attrs))
      assert response(watch(), 404)
      assert {:error, :unavailable} = save(ctx, :public)
      Repo.update!(change(updated, Map.take(ctx.embed, Keyword.keys(attrs))))
    end

    Repo.update!(change(ctx.space, hotlink_protection_enabled: true))
    assert response(watch(), 404)
    assert {:error, :unavailable} = save(ctx, :public)
  end

  defp change_visibility(embed, visibility) do
    Oban.Testing.with_testing_mode(:manual, fn ->
      assert {:ok, _} = Playback.request_visibility(embed, visibility)
      assert watch().status == 404
    end)

    assert :ok = PlaybackVisibilityWorker.perform(%Oban.Job{args: %{"embed_id" => embed.id}})
  end

  defp make_private(embed) do
    Repo.update!(change(embed, playback_visibility: :private, playback_status: :private))
  end

  defp watch_token(conn) do
    assert conn.status == 200

    [token] =
      conn.resp_body
      |> LazyHTML.from_document()
      |> LazyHTML.query("[data-watch-player]")
      |> LazyHTML.attribute("token")

    token
  end

  defp og_image do
    html = LazyHTML.from_document(html_response(watch(), 200))
    [image] = html |> LazyHTML.query("meta[property='og:image']") |> LazyHTML.attribute("content")
    image
  end

  defp insert_rendition(video, type, container) do
    Repo.insert!(%Rendition{
      video_id: video.id,
      rendition_key: "Spectrum01/#{type}.#{container}",
      type: type,
      container: container,
      progress: 100.0
    })
  end

  defp media(token) do
    params = if token, do: %{"token" => token}, else: %{}
    get(build_conn(), @media <> "/playlist.m3u8", params)
  end

  defp configure(key, value) do
    old = Application.fetch_env(:mave_core, key)
    Application.put_env(:mave_core, key, value)

    on_exit(fn ->
      case old do
        :error -> Application.delete_env(:mave_core, key)
        {:ok, value} -> Application.put_env(:mave_core, key, value)
      end
    end)
  end

  defp watch(conn \\ build_conn()), do: get(conn, @base <> @path)

  defp unlock(conn, password) do
    [_, csrf] = Regex.run(~r/name="_csrf_token" value="([^"]+)"/, conn.resp_body)
    conn |> recycle() |> post(@base <> @path, %{"password" => password, "_csrf_token" => csrf})
  end

  defp save(ctx, mode, password \\ nil),
    do: VideoShares.save(ctx.user, ctx.space, ctx.embed.id, mode, password)
end
