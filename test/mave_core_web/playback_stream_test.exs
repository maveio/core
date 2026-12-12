defmodule MaveCoreWeb.PlaybackStreamTest do
  use ExUnit.Case, async: true

  import Plug.Conn
  import Plug.Test

  alias MaveCoreWeb.PlaybackStream

  defmodule Origin do
    @behaviour Plug
    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      send(opts[:owner], {:origin_request, conn.req_headers})
      conn = put_resp_header(conn, "content-type", "audio/mpeg")
      conn = put_resp_header(conn, "access-control-allow-origin", "https://player.example.org")

      case get_req_header(conn, "range") do
        ["bytes=0-2"] ->
          conn |> put_resp_header("content-range", "bytes 0-2/5") |> send_resp(206, "abc")

        [] ->
          send_resp(conn, 200, "abcde")

        _ ->
          send_resp(conn, 416, "")
      end
    end
  end

  setup do
    server =
      start_supervised!(
        {Bandit, plug: {Origin, owner: self()}, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}/audio.mp3"}
  end

  test "an eligible browser reads partial media without following a redirect", %{url: url} do
    origin = "https://player.example.org"

    result =
      conn(:get, "/")
      |> put_req_header("origin", origin)
      |> put_req_header("range", "bytes=0-2")
      |> put_req_header("authorization", "Bearer example")
      |> put_req_header("cookie", "example=1")
      |> put_resp_header("cache-control", "private, no-store")
      |> PlaybackStream.serve(url)

    assert result.status == 206
    assert result.resp_body == "abc"
    assert get_resp_header(result, "content-range") == ["bytes 0-2/5"]
    assert get_resp_header(result, "access-control-allow-origin") == [origin]
    assert get_resp_header(result, "cache-control") == ["private, no-store"]
    assert get_resp_header(result, "location") == []
    assert_received {:origin_request, headers}
    assert {"origin", origin} in headers
    refute Enum.any?(headers, fn {k, _} -> k in ["authorization", "cookie"] end)
  end

  test "full reads stream the body without exposing storage redirects", %{url: url} do
    result =
      conn(:get, "/")
      |> put_req_header("origin", "https://player.example.org")
      |> PlaybackStream.serve(url)

    assert result.status == 200
    assert result.resp_body == "abcde"
    assert get_resp_header(result, "content-type") == ["audio/mpeg"]
  end

  test "unsatisfiable ranges do not return media", %{url: url} do
    result =
      conn(:get, "/")
      |> put_req_header("origin", "https://player.example.org")
      |> put_req_header("range", "bytes=100-")
      |> PlaybackStream.serve(url)

    assert result.status == 416
    assert result.resp_body == ""
  end

  test "disallowed origins cannot read the body", %{url: url} do
    for origin <- ["https://unrelated.example.org", "null"] do
      result =
        conn(:get, "/")
        |> put_req_header("origin", origin)
        |> put_resp_header("access-control-allow-origin", "*")
        |> PlaybackStream.serve(url)

      assert {403, _, ""} = sent_resp(result)
      assert get_resp_header(result, "access-control-allow-origin") == []
    end
  end

  test "non-browser requests still redirect", %{url: url} do
    result = PlaybackStream.serve(conn(:get, "/"), url)
    assert result.status == 302
    assert get_resp_header(result, "location") == [url]
    refute_received {:origin_request, _}
  end
end
