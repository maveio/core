defmodule MaveCoreWeb.UserLiveAuthTest do
  use MaveCoreWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias MaveCore.Accounts

  test "a dashboard mount resolves the session once per render", %{conn: conn} do
    {:ok, user} =
      Accounts.create_user("live-auth-#{System.unique_integer([:positive])}@example.com")

    {:ok, {user, login_token}} = Accounts.login_user(Accounts.generate_user_login_token(user))
    session_token = Accounts.generate_user_session_token(login_token, user)

    conn =
      case System.get_env("MAVE_MANAGE_HOST") do
        host when is_binary(host) and host != "" -> %{conn | host: host}
        _ -> conn
      end
      |> init_test_session(user_token: session_token)

    test_pid = self()
    handler = "live-auth-session-queries-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:mave_core, :repo, :query],
      fn _event, _measurements, %{source: source}, _config ->
        if source == "user_tokens", do: send(test_pid, :session_lookup)
      end,
      nil
    )

    try do
      assert {:ok, _view, html} = live(conn, "/videos")
      assert html =~ ~s(id="sidebar")
    after
      :telemetry.detach(handler)
    end

    # One lookup for the disconnected render (shared by the router and the
    # LiveView) and one for the connected mount.
    assert_received :session_lookup
    assert_received :session_lookup
    refute_received :session_lookup
  end
end
