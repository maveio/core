defmodule MaveCoreWeb.Plugs.VideoShareHost do
  @moduledoc "Isolate watch pages from the dashboard, its routes and its session."
  @behaviour Plug
  import Plug.Conn
  alias MaveCore.VideoShares
  alias MaveCoreWeb.{BrowserSecurity, VideoShareHTML}
  alias MaveCoreWeb.Plugs.{EventIngestRateLimit, Maintenance}
  alias Phoenix.HTML.Safe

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
        {"GET", :public} -> page(conn, embed, true)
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

    cond do
      conn.method == "POST" -> unlock(conn, share)
      conn.cookies[@cookie] == share.id -> page(conn, embed, false)
      true -> prompt(conn, 200)
    end
  end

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
        |> put_resp_cookie(@cookie, share.id,
          sign: true,
          http_only: true,
          same_site: "Lax",
          path: conn.request_path,
          max_age: 14_400,
          secure: VideoShares.origin().scheme == "https"
        )
        |> put_resp_header("location", conn.request_path)
        |> send_resp(303, "")

      true ->
        prompt(conn, 403)
    end
  end

  defp prompt(conn, status) do
    html =
      VideoShareHTML.watch(%{
        embed: nil,
        error: status == 403,
        public: false,
        path: conn.request_path
      })

    send_html(conn, status, html)
  end

  defp page(conn, embed, public) do
    html =
      VideoShareHTML.watch(%{embed: embed, error: false, public: public, path: conn.request_path})

    send_html(conn, 200, html)
  end

  defp send_html(conn, status, html) do
    conn
    |> put_resp_content_type("text/html")
    |> send_resp(status, Safe.to_iodata(html))
  end

  defp missing(conn), do: send_resp(conn, 404, "Not found")
end
