defmodule MaveCoreWeb.Plugs.PlaybackCORS do
  @moduledoc false

  import Plug.Conn

  alias MaveCore.Media.Storage
  alias MaveCore.Spaces
  alias MaveCoreWeb.Plugs.CORS

  @methods "GET, HEAD, OPTIONS"

  # Both playback hostnames and API paths resolve the space before preflight.
  def call(conn, %{space: %{hotlink_protection_enabled: true} = space}) do
    conn = put_resp_header(conn, "vary", "Origin")

    case get_req_header(conn, "origin") do
      [] -> CORS.respond(conn, @methods)
      [origin] -> check_origin(conn, space, origin)
      _ -> deny(conn)
    end
  end

  def call(conn, nil), do: CORS.respond(conn, @methods)

  def call(conn, _embed) do
    conn |> put_resp_header("access-control-allow-origin", "*") |> CORS.respond(@methods)
  end

  defp check_origin(conn, space, origin) do
    origins =
      space |> Spaces.list_domains() |> Enum.map(& &1.domain) |> Storage.build_allowed_origins()

    if allowed?(origin, origins) do
      conn |> put_resp_header("access-control-allow-origin", origin) |> CORS.respond(@methods)
    else
      deny(conn)
    end
  end

  defp allowed?(origin, origins) do
    case URI.new(origin) do
      {:ok,
       %URI{scheme: scheme, host: host, path: nil, query: nil, fragment: nil, userinfo: nil} = uri}
      when scheme in ["http", "https"] and is_binary(host) ->
        origin in origins or Enum.any?(origins, &wildcard?(&1, uri))

      _ ->
        false
    end
  end

  defp wildcard?(pattern, uri) do
    case String.split(pattern, "*", parts: 2) do
      [prefix, ""] ->
        String.ends_with?(prefix, ":") and String.starts_with?(URI.to_string(uri), prefix)

      [prefix, "." <> _ = suffix] ->
        prefix == uri.scheme <> "://" and uri.port == URI.default_port(uri.scheme) and
          String.ends_with?(uri.host, suffix) and byte_size(uri.host) > byte_size(suffix)

      _ ->
        false
    end
  end

  defp deny(conn), do: conn |> send_resp(403, "") |> halt()
end
