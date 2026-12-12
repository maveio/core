defmodule MaveCoreWeb.PlaybackStream do
  @moduledoc false

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  # A cross-origin redirect replaces the browser's Origin with null.
  # Only relay authorized media requests that need their original Origin.
  def serve(conn, signed_url) do
    case get_req_header(conn, "origin") do
      [] -> redirect(conn, external: signed_url)
      ["null"] -> denied(conn)
      [origin] -> stream(conn, signed_url, origin)
      _ -> denied(conn)
    end
  end

  defp stream(conn, signed_url, origin) do
    headers = [{"origin", origin} | Enum.filter(conn.req_headers, &(elem(&1, 0) == "range"))]
    request = Finch.build(:get, signed_url, headers)
    conn = delete_resp_header(conn, "access-control-allow-origin")

    case Finch.stream_while(request, Req.Finch, conn, &handle(&1, &2, origin)) do
      {:ok, result} -> result
      {:error, _, %{state: :chunked} = result} -> result
      {:error, _, _} -> send_resp(conn, 502, "Media unavailable")
    end
  end

  defp handle({:status, status}, conn, _) when status in [200, 206],
    do: {:cont, put_status(conn, status)}

  defp handle({:status, 416}, conn, _), do: {:halt, send_resp(conn, 416, "")}
  defp handle({:status, _}, conn, _), do: {:halt, send_resp(conn, 404, "Media unavailable")}

  defp handle({:headers, headers}, conn, origin) do
    if {"access-control-allow-origin", origin} in headers do
      conn =
        conn
        |> put_resp_header("access-control-allow-origin", origin)
        |> put_resp_header("access-control-expose-headers", "Accept-Ranges, Content-Range")
        |> put_resp_header("content-security-policy", "default-src 'none'; sandbox")
        |> copy_headers(headers)
        |> send_chunked(conn.status)

      {:cont, conn}
    else
      {:halt, denied(conn)}
    end
  end

  defp handle({:data, data}, conn, _) do
    case chunk(conn, data) do
      {:ok, conn} -> {:cont, conn}
      {:error, _} -> {:halt, conn}
    end
  end

  defp handle({:trailers, _}, conn, _), do: {:cont, conn}

  defp copy_headers(conn, headers) do
    Enum.reduce(headers, conn, fn
      {key, value}, acc when key in ["content-type", "content-range", "accept-ranges"] ->
        put_resp_header(acc, key, value)

      _, acc ->
        acc
    end)
  end

  defp denied(conn),
    do: conn |> delete_resp_header("access-control-allow-origin") |> send_resp(403, "")
end
