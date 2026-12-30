defmodule MaveCoreWeb.Live.Dashboard.VideoImportTest do
  use MaveCoreWeb.ConnCase, async: false
  use Oban.Testing, repo: MaveCore.Repo

  import MaveCore.TestSupport.VimeoStub, only: [video: 1, video: 2]
  import Phoenix.LiveViewTest

  alias MaveCore.Accounts
  alias MaveCore.Embeds
  alias MaveCore.Repo
  alias MaveCore.TestSupport.VimeoStub
  alias MaveCore.VideoImports
  alias MaveCore.VideoImports.Import
  alias MaveCore.Workers.VideoImportWorker

  test "the import is hidden until Vimeo is configured", %{conn: conn} do
    {conn, space} = authenticated_conn(conn)
    videos_path = "/#{space.id}/videos"

    {:ok, view, _html} = live(conn, videos_path)
    refute has_element?(view, "#videos-create-button-import")
    assert {:error, {:redirect, %{to: ^videos_path}}} = live(conn, "/#{space.id}/import")
    assert conn |> get("/#{space.id}/import/vimeo/connect") |> response(404)

    VimeoStub.install()
    {:ok, view, _html} = live(conn, videos_path)
    view |> element("#videos-create-button-import") |> render_click()
    assert_redirect(view, "/#{space.id}/import")
  end

  test "connects, reviews, imports and maps old embeds to new ones", %{conn: conn} do
    library = %{videos: [video(1), video(2, %{"name" => "=HYPERLINK(\"x\")"})]}
    VimeoStub.install(library)
    {conn, space} = authenticated_conn(conn)

    {:ok, view, _html} = live(conn, "/#{space.id}/import")
    assert has_element?(view, "#import-connect a[href='/#{space.id}/import/vimeo/connect']")

    {conn, state} = authorize(conn, space)
    conn = manual(fn -> get(conn, "/imports/vimeo/callback?code=code&state=#{state}") end)
    assert redirected_to(conn) == "/#{space.id}/import"

    {:ok, view, _html} = live(conn, "/#{space.id}/import")
    assert has_element?(view, "#import-scanning")

    import = VideoImports.current(space)
    work(import, "list")
    refute has_element?(view, "#import-report")
    assert has_element?(view, "#import-ready", "2 videos are ready to import")

    # The page runs its job right away here, so let that one wait for Vimeo.
    VimeoStub.serve(%{status: 429})
    view |> element("#import-start") |> render_click()
    VimeoStub.serve(library)
    work(import, "copy")
    assert has_element?(view, "#import-running", "0 of 2 videos done")

    # A video that is still processing is not offered as a replacement yet.
    refute report(conn, space, import) =~ "mave-player"

    for item <- VideoImports.report(import) do
      space.hash
      |> Embeds.latest_flow_run(item.embed.hash)
      |> Ecto.Changeset.change(status: "succeeded")
      |> Repo.update!()
    end

    work(import, "copy")
    assert has_element?(view, "#import-completed", "2 videos are now in Mave")

    [_newest, oldest] = VideoImports.report(import)
    assert has_element?(view, "#import-report")
    csv = report(conn, space, import)
    assert csv =~ ~s("https://player.vimeo.com/video/1","public")
    assert csv =~ ~s(<mave-player embed=""#{space.hash}#{oldest.embed.hash}""></mave-player>)

    # Titles come from outside, so a spreadsheet must not run them.
    assert csv =~ ~s("'=HYPERLINK)
  end

  test "a callback without this browser's request is rejected", %{conn: conn} do
    VimeoStub.install()
    {conn, space} = authenticated_conn(conn)

    assert conn |> get("/imports/vimeo/callback?code=code&state=x") |> redirected_to() ==
             "/videos"

    {conn, _state} = authorize(conn, space)
    conn = get(conn, "/imports/vimeo/callback?code=code&state=forged")
    assert redirected_to(conn) == "/videos"
    refute_received {:vimeo, "POST", _path}
    assert Repo.aggregate(Import, :count) == 0
  end

  test "explains a refused or incomplete permission", %{conn: conn} do
    VimeoStub.install(%{token: %{"scope" => "public private"}})
    {conn, space} = authenticated_conn(conn)

    {denied, state} = authorize(conn, space)
    denied = get(denied, "/imports/vimeo/callback?error=access_denied&state=#{state}")
    assert Phoenix.Flash.get(denied.assigns.flash, :error) == "Vimeo was not connected."

    {partial, state} = authorize(conn, space)
    partial = get(partial, "/imports/vimeo/callback?code=code&state=#{state}")
    assert Phoenix.Flash.get(partial.assigns.flash, :error) =~ "video files"
    assert_received {:vimeo, "DELETE", "/tokens"}
    assert Repo.aggregate(Import, :count) == 0
  end

  test "disconnecting asks for confirmation", %{conn: conn} do
    VimeoStub.install(%{videos: [video(1)]})
    {conn, space, import} = listed_import(conn)

    {:ok, view, _html} = live(conn, "/#{space.id}/import")
    view |> element("#import-stop") |> render_click()
    assert Repo.reload(import).status == :ready

    render_click(view, "stop")
    assert has_element?(view, "#import-connect")
    assert %Import{status: :cancelled, access_token: nil} = Repo.reload(import)
  end

  test "another member's space cannot be connected or read", %{conn: conn} do
    VimeoStub.install(%{videos: [video(1)]})
    {_conn, space, import} = listed_import(conn)
    {other_conn, other_space} = authenticated_conn(conn)

    assert other_conn |> get("/#{space.id}/import/vimeo/connect") |> response(404)
    assert other_conn |> get("/#{space.id}/import/#{import.id}/report.csv") |> response(404)
    assert other_conn |> get("/#{other_space.id}/import/#{import.id}/report.csv") |> response(404)
  end

  defp listed_import(conn) do
    {conn, space} = authenticated_conn(conn)
    {conn, state} = authorize(conn, space)
    conn = manual(fn -> get(conn, "/imports/vimeo/callback?code=code&state=#{state}") end)
    import = VideoImports.current(space)
    work(import, "list")
    {conn, space, import}
  end

  defp authorize(conn, space) do
    conn = get(conn, "/#{space.id}/import/vimeo/connect")
    uri = conn |> redirected_to() |> URI.parse()
    query = URI.decode_query(uri.query)

    assert uri.host == "api.vimeo.com"
    assert query["scope"] == "private video_files"
    assert query["redirect_uri"] =~ "/imports/vimeo/callback"
    {conn, query["state"]}
  end

  defp report(conn, space, import),
    do: conn |> get("/#{space.id}/import/#{import.id}/report.csv") |> response(200)

  defp manual(fun), do: Oban.Testing.with_testing_mode(:manual, fun)

  defp work(import, step) do
    manual(fn ->
      perform_job(VideoImportWorker, %{"import_id" => import.id, "step" => step})
    end)
  end

  defp authenticated_conn(conn) do
    {:ok, user} =
      Accounts.create_user("import-ui-#{System.unique_integer([:positive])}@example.com")

    {:ok, {user, login_token}} =
      user |> Accounts.generate_user_login_token() |> Accounts.login_user()

    session_token = Accounts.generate_user_session_token(login_token, user)

    conn = conn |> with_manage_host() |> init_test_session(user_token: session_token)
    {conn, user.current_space_membership.space}
  end

  defp with_manage_host(conn) do
    case System.get_env("MAVE_MANAGE_HOST") do
      host when is_binary(host) and host != "" -> %{conn | host: host}
      _ -> conn
    end
  end
end
