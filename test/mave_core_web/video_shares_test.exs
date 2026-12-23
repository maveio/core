defmodule MaveCoreWeb.VideoSharesTest do
  use MaveCore.DataCase, async: false
  import Phoenix.ConnTest
  import Plug.Conn
  alias MaveCore.{Accounts, VideoShares}
  alias MaveCore.Assets.{Asset, Video}
  alias MaveCore.Embeds.Embed

  @endpoint MaveCoreWeb.Endpoint
  @base "https://watch.example.test"
  @path "/demo1Spectrum01"

  setup do
    configure(:video_share_url, @base)
    configure(:usage_limits_backend, nil)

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
    %{space: space, user: user, embed: embed}
  end

  test "links are opt-in, host scoped and revocable", ctx do
    assert response(watch(), 404)
    assert response(get(build_conn(), @base <> "/login"), 404)
    assert {:ok, _} = save(ctx, :public)
    conn = watch()
    html = html_response(conn, 200)
    assert html =~ ~s(embed="demo1Spectrum01")
    assert html =~ "</mave-player>"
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

  test "blocked spaces and protected or archived videos cannot be shared", ctx do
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
