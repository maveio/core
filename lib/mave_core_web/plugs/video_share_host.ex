defmodule MaveCoreWeb.Plugs.VideoShareHost do
  @moduledoc "Isolate watch pages from the dashboard, its routes and its session."
  @behaviour Plug
  import Plug.Conn
  alias MaveCore.{Playback, VideoShares}
  alias MaveCoreWeb.{BrowserSecurity, VideoShareHTML}
  alias MaveCoreWeb.Plugs.{EventIngestRateLimit, Maintenance}

  @session_options [
    store: :cookie,
    key: "_watch_session",
    signing_salt: "watch_session",
    same_site: "Lax"
  ]
  @session Plug.Session.init(@session_options)
  @secure_session Plug.Session.init([secure: true] ++ @session_options)
  @csrf Plug.CSRFProtection.init([])
  @cookie "_watch_access"
  @external_resource Path.join(__DIR__, "watch.js")
  @script File.read!(@external_resource)

  def init(opts), do: Maintenance.init(opts)

  def call(conn, opts) do
    case VideoShares.origin() do
      %URI{host: host, path: prefix} when host == conn.host ->
        route(conn, prefix || "", opts)

      _ ->
        conn
    end
  end

  defp route(conn, prefix, opts) do
    if prefix == "" or conn.request_path == prefix or
         String.starts_with?(conn.request_path, prefix <> "/") do
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_resp_header("x-robots-tag", "noindex, nofollow")
      |> put_resp_header("referrer-policy", "no-referrer")
      |> Phoenix.Controller.put_secure_browser_headers()
      |> BrowserSecurity.call([])
      |> Maintenance.call(opts)
      |> dispatch(String.replace_prefix(conn.request_path, prefix, ""))
      |> halt()
    else
      conn
    end
  end

  defp dispatch(%{halted: true} = conn, _), do: conn

  defp dispatch(%{method: "GET"} = conn, "/watch.js") do
    conn |> put_resp_content_type("text/javascript") |> send_resp(200, @script)
  end

  defp dispatch(%{method: method} = conn, "/" <> id)
       when method in ["GET", "POST"] and byte_size(id) == 15 do
    with true <- Regex.match?(~r/\A[A-Za-z0-9]+\z/, id),
         {:ok, embed, share} <- VideoShares.lookup(id) do
      case {method, VideoShares.mode(share)} do
        {"GET", :public} -> page(conn, embed, share, grant_expiry())
        {_, :password} -> password_page(conn, embed, share)
        _ -> missing(conn)
      end
    else
      _ -> missing(conn)
    end
  end

  defp dispatch(conn, _), do: missing(conn)

  defp password_page(conn, embed, share) do
    session = if VideoShares.origin().scheme == "https", do: @secure_session, else: @session

    conn =
      conn |> Plug.Session.call(session) |> fetch_session() |> Plug.CSRFProtection.call(@csrf)

    conn = fetch_cookies(conn, signed: [@cookie])

    now = System.system_time(:second)

    case {conn.method, conn.cookies[@cookie]} do
      {"POST", _} ->
        unlock(conn, share)

      {"GET", {id, expiry}} when id == share.id and is_integer(expiry) and expiry > now ->
        page(conn, embed, share, expiry)

      _ ->
        prompt(conn, 200)
    end
  end

  defp grant_expiry, do: System.system_time(:second) + VideoShares.grant_ttl()

  defp unlock(conn, share) do
    conn =
      EventIngestRateLimit.call(conn,
        bucket: :watch_password,
        interval_ms: 60_000,
        max_requests: 10
      )

    cond do
      conn.halted ->
        conn

      VideoShares.verify(share, conn.body_params["password"]) ->
        conn
        |> put_resp_cookie(@cookie, {share.id, grant_expiry()},
          sign: true,
          http_only: true,
          same_site: "Lax",
          path: conn.request_path,
          max_age: VideoShares.grant_ttl(),
          secure: VideoShares.origin().scheme == "https"
        )
        |> put_resp_header("location", conn.request_path)
        |> send_resp(303, "")

      true ->
        prompt(conn, 403)
    end
  end

  defp prompt(conn, status) do
    render_watch(conn, status, nil, false, nil)
  end

  defp page(conn, embed, share, expiry) do
    token = if Playback.protected?(embed), do: Playback.watch_token(embed, share.id, expiry)
    render_watch(conn, 200, embed, VideoShares.mode(share) == :public, token)
  end

  defp render_watch(conn, status, embed, public, token) do
    conn
    |> put_status(status)
    |> Phoenix.Controller.put_view(html: VideoShareHTML)
    |> Phoenix.Controller.render("watch.html",
      embed: embed,
      playback_token: token,
      error: status == 403,
      public: public,
      path: conn.request_path
    )
  end

  defp missing(conn), do: send_resp(conn, 404, "Not found")
end
