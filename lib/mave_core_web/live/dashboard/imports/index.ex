defmodule MaveCoreWeb.Dashboard.Imports.Index do
  @moduledoc false

  use MaveCoreWeb, :live_view
  import MaveCoreWeb.DashboardComponents, except: [icon: 1]

  alias MaveCore.Embeds
  alias MaveCore.UsageLimits
  alias MaveCore.VideoImports
  alias MaveCoreWeb.DashboardRoutes
  alias Phoenix.LiveView.JS

  @visible_items 50

  def mount(_params, _session, socket) do
    space = socket.assigns.current_space
    if connected?(socket), do: VideoImports.subscribe(space)

    socket =
      socket
      |> assign(:page_title, gettext("Import from Vimeo"))
      |> assign(:settings_open, false)
      |> assign(:enabled, VideoImports.enabled?())
      |> assign(:confirm_stop, false)
      |> load()

    if socket.assigns.enabled or socket.assigns.import,
      do: {:ok, socket},
      else: {:ok, redirect(socket, to: DashboardRoutes.videos_path(space))}
  end

  def handle_info({:video_import_updated, _id}, socket), do: {:noreply, load(socket)}

  def handle_event("start", _params, %{assigns: %{import: %{} = import}} = socket) do
    case VideoImports.start(import) do
      {:ok, _import} ->
        {:noreply, load(socket)}

      {:error, _reason} ->
        {:noreply, socket |> put_flash(:error, gettext("Could not start this import")) |> load()}
    end
  end

  def handle_event("ask_stop", _params, socket),
    do: {:noreply, assign(socket, :confirm_stop, true)}

  def handle_event("cancel_stop", _params, socket),
    do: {:noreply, assign(socket, :confirm_stop, false)}

  def handle_event("stop", _params, %{assigns: %{import: %{} = import}} = socket) do
    # Already finished is the same outcome for the person who asked to stop.
    _ = VideoImports.stop(import)
    {:noreply, socket |> assign(:confirm_stop, false) |> load()}
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  def render(assigns) do
    ~H"""
    <div id="video-import" class="h-full flex flex-col">
      <.title title={gettext("Import from Vimeo")}>
        <div :if={VideoImports.active?(@import)} class="flex items-center">
          <.dash_button id="import-stop" type="button" phx-click="ask_stop">
            {gettext("disconnect")}
          </.dash_button>
        </div>
      </.title>

      <div class="flex-1 overflow-y-auto">
        <div class="max-w-screen-xl mx-auto px-16 pt-8 pb-16 w-full">
          <.status
            import={@import}
            summary={@summary}
            limit_help={@limit_help}
            space={@current_space}
            enabled={@enabled}
          />

          <div :if={@items != []} class="mt-12">
            <div class="flex items-center mb-4">
              <.subtitle label={gettext("Videos")} />
              <.link
                :if={@import.status in [:running, :paused, :cancelled]}
                id="import-report"
                href={DashboardRoutes.import_report_path(@current_space, @import.id)}
                download
                class="flex-none text-sm text-blue-500 hover:text-blue-600"
              >
                {gettext("Download list of old and new embeds")}
              </.link>
            </div>

            <div id="import-items">
              <.data_table variant={:compact}>
                <:header>
                  <.data_table_header_cell variant={:compact} width="40%">
                    {gettext("Video")}
                  </.data_table_header_cell>
                  <.data_table_header_cell variant={:compact} width="25%">
                    {gettext("Vimeo address")}
                  </.data_table_header_cell>
                  <.data_table_header_cell variant={:compact} width="35%">
                    {gettext("Status")}
                  </.data_table_header_cell>
                </:header>
                <.data_table_row
                  :for={item <- @items}
                  id={"import-item-#{item.id}"}
                  variant={:compact}
                >
                  <.data_table_cell variant={:compact} width="40%">
                    <.link
                      :if={path = embed_path(@current_space, item)}
                      navigate={path}
                      class="truncate text-stone-600 hover:text-blue-500"
                    >
                      {video_title(item)}
                    </.link>
                    <span
                      :if={!embed_path(@current_space, item)}
                      class="truncate text-stone-600"
                      title={video_title(item)}
                    >
                      {video_title(item)}
                    </span>
                  </.data_table_cell>
                  <.data_table_cell variant={:compact} width="25%">
                    <span class="truncate" title={item.external_url}>
                      {String.replace_prefix(item.external_url || "", "https://", "")}
                    </span>
                  </.data_table_cell>
                  <.data_table_cell variant={:compact} width="35%">
                    <span class="truncate" title={item_status(item)}>{item_status(item)}</span>
                  </.data_table_cell>
                </.data_table_row>
              </.data_table>
            </div>

            <p :if={@summary.total > length(@items)} class="mt-4 text-sm text-stone-400">
              {gettext("Showing %{shown} of %{total} videos. The download contains all of them.",
                shown: length(@items),
                total: @summary.total
              )}
            </p>
          </div>
        </div>
      </div>

      <.dialog
        id="import-stop-dialog"
        show={@confirm_stop}
        title={gettext("Disconnect Vimeo?")}
        confirm_label={gettext("disconnect")}
        on_confirm={JS.push("stop")}
        on_cancel={JS.push("cancel_stop")}
      >
        {gettext("Videos that are not copied yet are left out. Copied videos stay in this space.")}
      </.dialog>
    </div>
    """
  end

  attr :import, :any, required: true
  attr :summary, :any, required: true
  attr :limit_help, :string, required: true
  attr :space, :any, required: true
  attr :enabled, :boolean, required: true

  defp status(%{import: %{status: :scanning}} = assigns) do
    ~H"""
    <.panel id="import-scanning" title={gettext("Listing your Vimeo videos")}>
      <p>
        {ngettext("%{count} video found so far.", "%{count} videos found so far.", @summary.total)}
        {gettext("You can leave this page.")}
      </p>
    </.panel>
    """
  end

  defp status(%{import: %{status: :ready}} = assigns) do
    ~H"""
    <.panel id="import-ready" title={ready_title(@summary)}>
      <p>
        {gettext("From %{account}, with titles, folders and the subtitles you added yourself.",
          account: @import.account_name || "Vimeo"
        )}
        {gettext("Nothing changes on Vimeo.")}
      </p>
      <.left_out summary={@summary} />
      <p :if={@summary.domain_restricted > 0} id="import-domain-notice">
        {ngettext(
          "%{count} video plays only on websites you chose on Vimeo. Mave does not copy that restriction.",
          "%{count} videos play only on websites you chose on Vimeo. Mave does not copy that restriction.",
          @summary.domain_restricted
        )}
      </p>
      <:action :if={@summary.pending > 0}>
        <.dash_button id="import-start" type="button" variant="primary" phx-click="start">
          {gettext("start import")}
        </.dash_button>
      </:action>
    </.panel>
    """
  end

  defp status(%{import: %{status: :running}} = assigns) do
    ~H"""
    <.panel id="import-running" title={gettext("Importing your videos")}>
      <.progress summary={@summary} />
      <p>
        {gettext("You can leave this page. Keep your Vimeo account until the import is complete.")}
      </p>
    </.panel>
    """
  end

  defp status(%{import: %{status: :paused, reason: "reconnect"}} = assigns) do
    ~H"""
    <.panel id="import-paused" title={gettext("Vimeo needs to be connected again")}>
      <.progress summary={@summary} />
      <p>{gettext("The import continues where it stopped.")}</p>
      <:action><.connect_link space={@space} label={gettext("connect Vimeo")} /></:action>
    </.panel>
    """
  end

  defp status(%{import: %{status: :paused}} = assigns) do
    ~H"""
    <.panel id="import-paused" title={gettext("Import paused")}>
      <.progress summary={@summary} />
      <p :if={@import.reason != "interrupted"}>{@limit_help}</p>
      <p :if={@import.reason == "interrupted"}>{gettext("Something went wrong while copying.")}</p>
      <:action>
        <.dash_button id="import-resume" type="button" variant="primary" phx-click="start">
          {gettext("continue")}
        </.dash_button>
      </:action>
    </.panel>
    """
  end

  defp status(%{import: %{status: :completed}} = assigns) do
    ~H"""
    <.panel id="import-completed" title={gettext("Import complete")}>
      <p>
        {ngettext(
          "%{count} video is now in Mave.",
          "%{count} videos are now in Mave.",
          @summary.completed
        )}
        {gettext("Vimeo is disconnected.")}
      </p>
      <.left_out summary={@summary} />
      <p>
        {gettext("Download the list of old and new embeds to replace the players on your website.")}
      </p>
      <:action>
        <.link
          id="import-report"
          href={DashboardRoutes.import_report_path(@space, @import.id)}
          download
          class={primary_link_class()}
        >
          {gettext("download list")}
        </.link>
        <.link
          :if={@enabled}
          id="import-again"
          href={DashboardRoutes.import_connect_path(@space)}
          class="ml-4 pt-2 text-sm text-stone-400 hover:text-blue-500"
        >
          {gettext("Import new videos from Vimeo")}
        </.link>
      </:action>
    </.panel>
    """
  end

  defp status(%{import: %{status: :failed}} = assigns) do
    ~H"""
    <.panel id="import-failed" title={gettext("Your Vimeo videos could not be listed")}>
      <p>{gettext("Nothing was imported.")}</p>
      <:action :if={@enabled}>
        <.connect_link space={@space} label={gettext("try again")} />
      </:action>
    </.panel>
    """
  end

  # No import yet, or the last one was stopped.
  defp status(assigns) do
    ~H"""
    <.panel id="import-connect" title={gettext("Move your Vimeo library to this space")}>
      <p>
        {gettext(
          "Copies your videos with their titles, folders and subtitles. You review the list first, and nothing changes on Vimeo."
        )}
      </p>
      <p>
        {gettext(
          "Afterwards you can download a list that maps every old embed to its new one. Your Vimeo plan needs access to video files, which starts at Standard."
        )}
      </p>
      <:action :if={@enabled}>
        <.connect_link space={@space} label={gettext("connect Vimeo")} />
      </:action>
    </.panel>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true
  slot :action

  defp panel(assigns) do
    ~H"""
    <section id={@id} class="max-w-2xl">
      <h2 class="text-xl font-medium text-stone-600">{@title}</h2>
      <div class="mt-3 space-y-3 text-sm leading-6 text-stone-500">{render_slot(@inner_block)}</div>
      <div :if={@action != []} class="mt-6 flex">{render_slot(@action)}</div>
    </section>
    """
  end

  attr :space, :any, required: true
  attr :label, :string, required: true

  # A link, because a form post to another site is blocked by the page policy.
  defp connect_link(assigns) do
    ~H"""
    <.link
      id="import-connect-link"
      href={DashboardRoutes.import_connect_path(@space)}
      class={primary_link_class()}
    >
      {@label}
    </.link>
    """
  end

  defp primary_link_class,
    do: "rounded-md bg-blue-500 px-4 pt-2 pb-2.5 text-sm font-medium text-white hover:bg-blue-600"

  attr :summary, :any, required: true

  defp progress(assigns) do
    selected = assigns.summary.total - assigns.summary.skipped
    finished = assigns.summary.completed + assigns.summary.failed
    percent = if selected > 0, do: div(finished * 100, selected), else: 0
    assigns = assign(assigns, selected: selected, finished: finished, percent: percent)

    ~H"""
    <p>{gettext("%{done} of %{total} videos done", done: @finished, total: @selected)}</p>
    <.progress_bar progress={@percent} label={gettext("Import progress")} size="md" />
    """
  end

  attr :summary, :any, required: true

  defp left_out(assigns) do
    ~H"""
    <div :if={@summary.reasons != []} id="import-left-out">
      <p>{gettext("Left out:")}</p>
      <ul class="list-disc pl-5">
        <li :for={{reason, count} <- @summary.reasons}>{count}: {reason_text(reason)}</li>
      </ul>
    </div>
    """
  end

  defp ready_title(%{pending: 0}), do: gettext("There are no videos to import")

  defp ready_title(%{pending: count}),
    do:
      ngettext("%{count} video is ready to import", "%{count} videos are ready to import", count)

  defp video_title(item), do: item.title || gettext("Untitled")

  defp item_status(%{status: :pending}), do: gettext("Ready")
  defp item_status(%{status: :processing}), do: gettext("Processing")

  defp item_status(%{status: :completed, reason: "subtitles"}),
    do: gettext("Imported, without some subtitles")

  defp item_status(%{status: :completed}), do: gettext("Imported")
  defp item_status(%{status: :skipped, reason: reason}), do: reason_text(reason)

  defp item_status(%{status: :failed, reason: reason}),
    do: gettext("Failed: %{reason}", reason: reason_text(reason))

  defp reason_text("already_imported"), do: gettext("already in this space")
  defp reason_text("no_file"), do: gettext("Vimeo does not share the video file")
  defp reason_text("not_ready"), do: gettext("not ready on Vimeo")
  defp reason_text("private"), do: gettext("private, and this space has no private playback")
  defp reason_text("removed"), do: gettext("no longer on Vimeo")
  defp reason_text("too_large"), do: gettext("larger than this space allows")
  defp reason_text("stopped"), do: gettext("stopped before it was copied")
  defp reason_text("deleted"), do: gettext("deleted during the import")
  defp reason_text("unavailable"), do: gettext("Vimeo could not deliver the file")
  defp reason_text(_reason), do: gettext("the video could not be processed")

  defp embed_path(space, %{embed: %{deleted_at: nil} = embed}),
    do: DashboardRoutes.video_path(space, Embeds.dashboard_embed_id(embed))

  defp embed_path(_space, _item), do: nil

  defp load(socket) do
    space = socket.assigns.current_space
    import = VideoImports.current(space)

    assign(socket,
      import: import,
      summary: import && VideoImports.summary(import),
      items: if(import, do: VideoImports.list_items(import, limit: @visible_items), else: []),
      limit_help: limit_help(space)
    )
  end

  defp limit_help(space) do
    default = gettext("This space cannot create more videos right now.")

    case UsageLimits.can_create_video_embed?(space) do
      {:error, reason} -> UsageLimits.restriction_copy(:create_video, reason)[:help] || default
      :ok -> gettext("This space can create videos again.")
    end
  end
end
