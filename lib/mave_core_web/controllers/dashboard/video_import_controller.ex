defmodule MaveCoreWeb.Dashboard.VideoImportController do
  @moduledoc false

  use MaveCoreWeb, :controller

  alias MaveCore.Accounts
  alias MaveCore.Embeds.SettingsSerializer
  alias MaveCore.Spaces.Space
  alias MaveCore.VideoImports
  alias MaveCore.VideoImports.{Import, Vimeo}
  alias MaveCoreWeb.DashboardRoutes

  @session_key :video_import_oauth

  @report_header [
    "Title",
    "Result",
    "Details",
    "Vimeo URL",
    "Vimeo embed URL",
    "Mave access",
    "Mave embed ID",
    "Mave iframe URL",
    "Mave embed code"
  ]

  def connect(conn, %{"space_id" => space_id}) do
    with true <- VideoImports.enabled?(),
         {:ok, space} <- space(conn, space_id) do
      state = 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

      conn
      |> put_session(@session_key, %{state: state, space_id: space.id})
      |> redirect(external: Vimeo.authorize_url(callback_url(), state))
    else
      _ -> not_found(conn)
    end
  end

  # Vimeo needs one fixed address, so the space comes from the session.
  def callback(conn, params) do
    request = get_session(conn, @session_key)
    conn = delete_session(conn, @session_key)

    with %{state: state, space_id: space_id} <- request,
         true <- matches?(params["state"], state),
         {:ok, space} <- space(conn, space_id) do
      conn
      |> put_result(finish(space, conn.assigns.current_user, params))
      |> redirect(to: DashboardRoutes.import_path(space))
    else
      _ ->
        conn
        |> put_flash(:error, gettext("This connection request has expired. Try again."))
        |> redirect(to: ~p"/videos")
    end
  end

  def report(conn, %{"space_id" => space_id, "id" => id}) do
    with {:ok, space} <- space(conn, space_id),
         %Import{} = import <- VideoImports.get(space, id) do
      rows = import |> VideoImports.report() |> Enum.map(&report_row(space, &1))

      send_download(conn, {:binary, csv([@report_header | rows])},
        filename: "vimeo-to-mave.csv",
        content_type: "text/csv"
      )
    else
      _ -> not_found(conn)
    end
  end

  defp finish(space, user, %{"code" => code}) when is_binary(code) do
    with {:ok, connection} <- Vimeo.connect(code, callback_url()),
         do: VideoImports.connect(space, user, connection)
  end

  defp finish(_space, _user, _params), do: {:error, :denied}

  defp put_result(conn, {:ok, _import}), do: conn
  defp put_result(conn, {:error, reason}), do: put_flash(conn, :error, connect_error(reason))

  defp connect_error(:denied), do: gettext("Vimeo was not connected.")

  defp connect_error(:missing_scope),
    do: gettext("Mave needs access to your private videos and video files to import them.")

  defp connect_error(:different_account),
    do: gettext("Connect the same Vimeo account, or stop the current import first.")

  defp connect_error(_reason), do: gettext("Could not connect to Vimeo. Try again.")

  defp report_row(space, item) do
    # An embed without a finished video is not a replacement yet.
    embed = if item.status in [:completed, :skipped], do: item.embed
    id = embed && SettingsSerializer.public_embed_id(space, embed)

    [
      item.title,
      to_string(item.status),
      item.reason,
      item.external_url,
      item.external_embed_url,
      embed && to_string(embed.playback_visibility),
      id,
      embed && SettingsSerializer.iframe_url(space, embed),
      id && ~s(<mave-player embed="#{id}"></mave-player>)
    ]
  end

  defp csv(rows) do
    Enum.map_join(rows, "\r\n", fn row -> Enum.map_join(row, ",", &csv_cell/1) end) <> "\r\n"
  end

  # Spreadsheets run cells that start with these characters as formulas.
  defp csv_cell(<<first, _rest::binary>> = value) when first in ~c"=+-@\t\r",
    do: csv_cell("'" <> value)

  defp csv_cell(value), do: ~s("#{value |> to_string() |> String.replace("\"", "\"\"")}")

  defp matches?(given, expected) when is_binary(given),
    do: Plug.Crypto.secure_compare(given, expected)

  defp matches?(_given, _expected), do: false

  defp callback_url do
    Application.get_env(:mave_core, :domain, MaveCoreWeb.Endpoint.url()) <>
      ~p"/imports/vimeo/callback"
  end

  defp space(conn, space_id) do
    case Accounts.set_current_space_by_id(conn.assigns.current_user, space_id) do
      {:ok, %{current_space_membership: %{space: %Space{} = space}}} -> {:ok, space}
      _ -> {:error, :not_found}
    end
  end

  defp not_found(conn), do: conn |> put_status(:not_found) |> text("Not found")
end
