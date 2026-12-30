defmodule MaveCore.TestSupport.VimeoStub do
  @moduledoc """
  Serves a small Vimeo library through `Req.Test`, for the calling test only.
  """

  import Plug.Conn

  alias MaveCore.VideoImports.Vimeo

  @env [:vimeo, :public_http_url_resolver, :flow_storage_adapter]

  def install(library \\ %{}) do
    previous = Map.new(@env, &{&1, Application.get_env(:mave_core, &1)})

    Application.put_env(:mave_core, :vimeo,
      client_id: "vimeo-client",
      client_secret: "vimeo-secret",
      req_options: [plug: {Req.Test, Vimeo}]
    )

    Application.put_env(:mave_core, :public_http_url_resolver, fn _host ->
      {:ok, [{93, 184, 216, 34}]}
    end)

    Application.put_env(
      :mave_core,
      :flow_storage_adapter,
      MaveCore.TestSupport.FlowStorageAdapterStub
    )

    ExUnit.Callbacks.on_exit(fn -> Enum.each(previous, &restore_env/1) end)

    serve(library)
  end

  defp restore_env({key, nil}), do: Application.delete_env(:mave_core, key)
  defp restore_env({key, value}), do: Application.put_env(:mave_core, key, value)

  def serve(library) do
    owner = self()

    Req.Test.stub(Vimeo, fn conn ->
      send(owner, {:vimeo, conn.method, conn.request_path})
      respond(conn, conn.method, conn.request_path, library)
    end)
  end

  def video(id, attrs \\ %{}) do
    Map.merge(
      %{
        "uri" => "/videos/#{id}",
        "name" => "Video #{id}",
        "link" => "https://vimeo.com/#{id}",
        "player_embed_url" => "https://player.vimeo.com/video/#{id}?app_id=1",
        "status" => "available",
        "privacy" => %{"view" => "anybody", "embed" => "public"},
        "parent_project" => nil,
        "download" => [
          %{"quality" => "hd", "height" => 1080, "size" => 900, "link" => file(id, "hd")},
          %{
            "quality" => "source",
            "height" => 1080,
            "size" => 1000,
            "type" => "video/quicktime",
            "link" => file(id, "source")
          }
        ]
      },
      attrs
    )
  end

  defp file(id, name), do: "https://files.example.com/#{name}/#{id}"

  defp respond(conn, _method, "/me" <> _, %{status: status}), do: status(conn, status)
  defp respond(conn, _method, "/videos" <> _, %{status: status}), do: status(conn, status)

  defp respond(conn, "POST", "/oauth/access_token", library) do
    Req.Test.json(
      conn,
      Map.merge(
        %{
          "access_token" => "member-token",
          "scope" => "public private video_files",
          "user" => %{"uri" => "/users/1", "name" => "Example Studio"}
        },
        Map.get(library, :token, %{})
      )
    )
  end

  defp respond(conn, "DELETE", "/tokens", _library), do: send_resp(conn, 204, "")

  # Two videos per page, so listing always has to follow the next page.
  defp respond(conn, "GET", "/me/videos", library) do
    page = conn |> fetch_query_params() |> then(&String.to_integer(&1.query_params["page"]))
    videos = Map.get(library, :videos, [])

    Req.Test.json(conn, %{
      "data" => Enum.slice(videos, (page - 1) * 2, 2),
      "paging" => %{"next" => if(length(videos) > page * 2, do: "/me/videos?page=#{page + 1}")}
    })
  end

  defp respond(conn, "GET", "/me/projects", library) do
    Req.Test.json(conn, %{
      "data" => Map.get(library, :folders, []),
      "paging" => %{"next" => nil}
    })
  end

  defp respond(conn, "GET", "/videos/" <> rest, library) do
    case String.split(rest, "/") do
      [id, "texttracks"] ->
        Req.Test.json(conn, %{"data" => library |> Map.get(:tracks, %{}) |> Map.get(id, [])})

      [id] ->
        case Enum.find(Map.get(library, :videos, []), &(&1["uri"] == "/videos/" <> id)) do
          nil -> send_resp(conn, 404, "")
          video -> Req.Test.json(conn, video)
        end
    end
  end

  # Vimeo answers with a redirect to the storage location of the original.
  defp respond(conn, "GET", "/source/" <> id, _library) do
    conn
    |> put_resp_header("location", "https://storage.example.com/original/#{id}")
    |> send_resp(302, "")
  end

  defp respond(conn, "GET", "/subtitles/" <> _name, _library),
    do: send_resp(conn, 200, "WEBVTT\n\n00:00:00.000 --> 00:00:01.000\nHello\n")

  defp respond(conn, "GET", _path, _library), do: send_resp(conn, 200, "video")

  defp status(conn, 429) do
    reset = DateTime.utc_now() |> DateTime.add(90) |> DateTime.to_iso8601()
    conn |> put_resp_header("x-ratelimit-reset", reset) |> send_resp(429, "")
  end

  defp status(conn, status), do: send_resp(conn, status, "")
end
