defmodule MaveCore.VideoImports.Vimeo do
  @moduledoc """
  Reads a member's own library through the Vimeo API.

  Members connect through OAuth only: Vimeo does not allow applications to
  collect personal access tokens. Reading video files needs the `video_files`
  scope and a Vimeo plan that includes file access.
  """

  alias MaveCore.PublicHttpUrl

  @api_url "https://api.vimeo.com"
  @accept "application/vnd.vimeo.*+json;version=3.4"
  @scopes ~w(private video_files)
  @page_size 100
  @max_redirects 5
  @max_subtitle_bytes 10 * 1024 * 1024
  @video_fields "uri,name,link,player_embed_url,status,privacy.view,privacy.embed," <>
                  "parent_project.uri,download,play"
  @folder_fields "uri,name,metadata.connections.parent_folder.uri"
  @text_track_fields "uri,active,type,language,provenance,link,download_links"

  # Everyone with the link or embed could already watch these.
  @shareable_views ~w(anybody unlisted disable)

  @type error ::
          :unauthorized
          | :not_found
          | {:rate_limited, pos_integer()}
          | {:unavailable, term()}

  def configured?, do: present?(client_id()) and present?(client_secret())

  def authorize_url(redirect_uri, state) do
    query =
      URI.encode_query(
        response_type: "code",
        client_id: client_id(),
        redirect_uri: redirect_uri,
        state: state,
        scope: Enum.join(@scopes, " ")
      )

    "#{api_url()}/oauth/authorize?#{query}"
  end

  @doc "Exchanges an authorization code for a token that can read the member's files."
  def connect(code, redirect_uri) when is_binary(code) do
    [
      method: :post,
      url: "/oauth/access_token",
      auth: {:basic, "#{client_id()}:#{client_secret()}"},
      json: %{grant_type: "authorization_code", code: code, redirect_uri: redirect_uri}
    ]
    |> request()
    |> case do
      {:ok, %{"access_token" => token, "scope" => scope, "user" => %{"uri" => account_id} = user}}
      when is_binary(token) and is_binary(scope) and is_binary(account_id) ->
        # Members can withhold individual scopes on Vimeo's consent screen.
        if @scopes -- String.split(scope) == [] do
          {:ok, %{access_token: token, account_id: account_id, account_name: user["name"]}}
        else
          _ = disconnect(token)
          {:error, :missing_scope}
        end

      {:ok, _body} ->
        {:error, {:unavailable, :unexpected_response}}

      {:error, _reason} = error ->
        error
    end
  end

  @doc "Asks Vimeo to revoke a token. The local copy must be removed regardless of the result."
  def disconnect(token) do
    case request(method: :delete, url: "/tokens", auth: {:bearer, token}) do
      {:ok, _body} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Returns one page of videos, oldest first, with whether another page follows."
  def list_videos(token, page) do
    params = [page: page, sort: "date", direction: "asc", fields: @video_fields]

    with {:ok, videos, more?} <- list(token, "/me/videos", params),
         do: {:ok, Enum.map(videos, &video/1), more?}
  end

  @doc ~S(Returns every folder as `%{id => %{"name" => _, "parent_id" => _}}`.)
  def list_folders(token, page \\ 1, acc \\ %{}) do
    with {:ok, folders, more?} <- list(token, "/me/projects", page: page, fields: @folder_fields) do
      acc = Enum.reduce(folders, acc, &put_folder/2)
      if more?, do: list_folders(token, page + 1, acc), else: {:ok, acc}
    end
  end

  def get_video(token, id) do
    with {:ok, body} <- get(token, id, fields: @video_fields), do: {:ok, video(body)}
  end

  @doc """
  Downloads the subtitles that the member supplied, as `%{language => WebVTT}`.

  Automatic transcripts are left out because processing creates its own.
  """
  def subtitles(token, id, normalize_language) when is_function(normalize_language, 1) do
    with {:ok, tracks, _more?} <- list(token, id <> "/texttracks", fields: @text_track_fields) do
      tracks
      |> Enum.filter(&supplied_subtitles?/1)
      |> Enum.sort_by(&{&1["active"] == true, &1["type"] == "subtitles"}, :desc)
      |> Enum.map(&{normalize_language.(&1["language"]), text_track_link(&1)})
      |> Enum.reject(fn {language, link} -> is_nil(language) or is_nil(link) end)
      |> Enum.uniq_by(&elem(&1, 0))
      |> download_subtitles()
    end
  end

  @doc """
  Follows Vimeo's redirects to the file itself.

  Processing deliberately refuses redirects, so every hop is checked here.
  """
  def resolve_file(url, redirects \\ @max_redirects)
  def resolve_file(_url, 0), do: {:error, {:unavailable, :too_many_redirects}}

  def resolve_file(url, redirects) do
    case fetch(url, headers: [{"range", "bytes=0-0"}], into: &halt/2) do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        {:ok, url}

      {:ok, %Req.Response{status: status} = response} when status in 300..399 ->
        case Req.Response.get_header(response, "location") do
          [location | _] ->
            url |> URI.merge(location) |> URI.to_string() |> resolve_file(redirects - 1)

          [] ->
            {:error, {:unavailable, :missing_redirect}}
        end

      {:ok, %Req.Response{status: status}} ->
        {:error, {:unavailable, status}}

      {:error, reason} ->
        {:error, {:unavailable, reason}}
    end
  end

  defp video(body) do
    file = best_file(body)

    %{
      id: body["uri"],
      title: body["name"],
      url: body["link"],
      embed_url: embed_url(body),
      folder_id: get_in(body, ["parent_project", "uri"]),
      shareable: get_in(body, ["privacy", "view"]) in @shareable_views,
      domain_restricted: get_in(body, ["privacy", "embed"]) == "whitelist",
      available: body["status"] in [nil, "available"],
      file: file
    }
  end

  # The bare player address is what a website embeds. Tracking parameters differ
  # per embed, but `h` is required to play an unlisted video.
  defp embed_url(%{"player_embed_url" => url}) when is_binary(url) do
    uri = URI.parse(url)
    query = uri.query |> Kernel.||("") |> URI.decode_query() |> Map.take(["h"])
    URI.to_string(%{uri | query: if(query == %{}, do: nil, else: URI.encode_query(query))})
  end

  defp embed_url(_body), do: nil

  # Prefer the original upload, then the largest rendition.
  defp best_file(body) do
    downloads = List.wrap(body["download"])
    progressive = List.wrap(get_in(body, ["play", "progressive"]))

    (downloads ++ progressive)
    |> Enum.filter(&video_file?/1)
    |> Enum.max_by(
      &{&1["quality"] == "source" or &1["rendition"] == "source", &1["height"] || 0,
       &1["size"] || 0},
      fn -> nil end
    )
    |> case do
      nil -> nil
      file -> %{url: file["link"], size: file["size"], content_type: content_type(file["type"])}
    end
  end

  defp video_file?(%{"link" => link} = file) when is_binary(link),
    do: file["rendition"] not in ["adaptive", "audio"] and file["quality"] not in ["hls", "audio"]

  defp video_file?(_file), do: false

  defp content_type("video/" <> _ = type), do: type
  defp content_type(_type), do: "video/mp4"

  defp put_folder(%{"uri" => id} = folder, acc) when is_binary(id) do
    parent_id = get_in(folder, ["metadata", "connections", "parent_folder", "uri"])
    Map.put(acc, id, %{"name" => folder["name"], "parent_id" => parent_id})
  end

  defp put_folder(_folder, acc), do: acc

  defp supplied_subtitles?(track) do
    track["type"] in ["subtitles", "captions"] and
      track["provenance"] in [nil, "user_uploaded"] and
      not String.contains?(track["language"] || "", "autogen")
  end

  defp text_track_link(track), do: get_in(track, ["download_links", "vtt"]) || track["link"]

  defp download_subtitles(tracks) do
    Enum.reduce_while(tracks, {:ok, %{}}, fn {language, link}, {:ok, acc} ->
      case fetch(link, into: &collect/2) do
        {:ok, %Req.Response{status: 200, body: body}} when is_binary(body) ->
          {:cont, {:ok, Map.put(acc, language, body)}}

        {:ok, %Req.Response{status: status}} ->
          {:halt, {:error, {:unavailable, status}}}

        {:error, reason} ->
          {:halt, {:error, {:unavailable, reason}}}
      end
    end)
  end

  defp collect({:data, data}, {request, response}) do
    body = response.body <> data

    if byte_size(body) > @max_subtitle_bytes,
      do: {:halt, {request, %{response | status: 413, body: ""}}},
      else: {:cont, {request, %{response | body: body}}}
  end

  defp halt({:data, _data}, acc), do: {:halt, acc}

  defp list(token, path, params) do
    case get(token, path, [per_page: @page_size] ++ params) do
      {:ok, %{"data" => data} = body} when is_list(data) ->
        {:ok, data, is_binary(get_in(body, ["paging", "next"]))}

      {:ok, _body} ->
        {:error, {:unavailable, :unexpected_response}}

      {:error, _reason} = error ->
        error
    end
  end

  defp get(token, path, params),
    do: request(method: :get, url: path, params: params, auth: {:bearer, token})

  defp request(options) do
    [base_url: api_url(), headers: [accept: @accept], retry: false, redirect: false]
    |> Keyword.merge(options)
    |> Keyword.merge(req_options())
    |> Req.request()
    |> case do
      {:ok, %Req.Response{status: status, body: body}} when status in 200..299 -> {:ok, body}
      {:ok, %Req.Response{status: 401}} -> {:error, :unauthorized}
      {:ok, %Req.Response{status: 404}} -> {:error, :not_found}
      {:ok, %Req.Response{status: 429} = response} -> {:error, {:rate_limited, wait(response)}}
      {:ok, %Req.Response{status: status}} -> {:error, {:unavailable, status}}
      {:error, reason} -> {:error, {:unavailable, reason}}
    end
  end

  # File and subtitle addresses come from the API response, so they get the same
  # address checks as any other remote media.
  defp fetch(url, options) do
    options = Keyword.merge([retry: false, decode_body: false, receive_timeout: 15_000], options)

    with {:ok, options} <- PublicHttpUrl.req_options(url, options) do
      options |> Keyword.merge(req_options()) |> Req.request()
    end
  end

  defp wait(response) do
    with [reset | _] <- Req.Response.get_header(response, "x-ratelimit-reset"),
         {:ok, reset, _offset} <- DateTime.from_iso8601(reset) do
      reset |> DateTime.diff(DateTime.utc_now()) |> max(5) |> min(300)
    else
      _ -> 60
    end
  end

  defp api_url, do: config(:api_url) || @api_url
  defp req_options, do: config(:req_options) || []
  defp client_id, do: config(:client_id) || System.get_env("VIMEO_CLIENT_ID")
  defp client_secret, do: config(:client_secret) || System.get_env("VIMEO_CLIENT_SECRET")
  defp config(key), do: :mave_core |> Application.get_env(:vimeo, []) |> Keyword.get(key)

  defp present?(value), do: is_binary(value) and String.trim(value) != ""
end
