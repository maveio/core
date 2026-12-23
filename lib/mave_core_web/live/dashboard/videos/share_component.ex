defmodule MaveCoreWeb.Dashboard.Videos.ShareComponent do
  @moduledoc false
  use MaveCoreWeb, :live_component

  import MaveCoreWeb.DashboardComponents,
    only: [copy_button: 1, dash_button: 1, dash_input: 1, modal: 1]

  alias MaveCore.{Embeds, UsageLimits, VideoShares}
  alias MaveCoreWeb.DashboardRoutes

  def open, do: JS.push("open", target: "#video-share-panel")

  @impl true
  def mount(socket) do
    {:ok, socket |> MaveCoreWeb.SpaceLiveAuth.attach_component() |> assign(open: false)}
  end

  @impl true
  def handle_event("open", _, socket) do
    with {:ok, embed} <-
           Embeds.resolve_dashboard_embed(socket.assigns.current_space, socket.assigns.embed_id),
         true <- VideoShares.shareable?(embed) and VideoShares.visible?(embed.space) do
      access = VideoShares.access(embed.space)
      share = if access == :ok, do: VideoShares.get(embed)
      {:noreply, socket |> assign(embed: embed, access: access) |> show_link(share)}
    else
      _ -> {:noreply, assign(socket, open: false)}
    end
  end

  def handle_event("close", _, socket), do: {:noreply, assign(socket, open: false)}

  @modes %{"unshared" => :unshared, "public" => :public, "password" => :password}

  def handle_event("select", %{"mode" => mode}, %{assigns: %{open: true, access: :ok}} = socket)
      when is_map_key(@modes, mode) do
    {:noreply, select_mode(socket, @modes[mode])}
  end

  def handle_event(
        "password",
        %{"password" => password},
        %{assigns: %{open: true, access: :ok, mode: :password}} = socket
      ) do
    {:noreply, save_link(socket, :password, password)}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp select_mode(%{assigns: %{saved: mode}} = socket, mode),
    do: assign(socket, mode: mode, error: nil)

  defp select_mode(socket, :public), do: save_link(socket, :public, nil)

  defp select_mode(%{assigns: %{saved: :unshared}} = socket, :password),
    do: assign(socket, mode: :password, error: nil)

  # A public link must stop working as soon as password protection is selected.
  defp select_mode(socket, mode) when mode in [:unshared, :password] do
    %{current_user: user, current_space: space, embed: embed} = socket.assigns

    case VideoShares.revoke(user, space, embed.id) do
      :ok -> socket |> show_link(nil) |> assign(:mode, mode)
      _ -> assign(socket, error: gettext("Unable to stop sharing this video."))
    end
  end

  defp save_link(socket, mode, password) do
    %{current_user: user, current_space: space, embed: embed} = socket.assigns

    case VideoShares.save(user, space, embed.id, mode, password) do
      {:ok, share} -> show_link(socket, share)
      {:error, :invalid_password} -> assign(socket, error: gettext("Enter a password."))
      _ -> assign(socket, error: gettext("Sharing is unavailable for this video."))
    end
  end

  defp show_link(socket, share) do
    saved = VideoShares.mode(share) || :unshared

    assign(socket,
      open: true,
      saved: saved,
      mode: saved,
      error: nil,
      url: share && VideoShares.url(socket.assigns.embed),
      revision: share && share.id
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div id="video-share-panel">
      <.modal
        :if={@open}
        id="share-modal"
        show
        title={gettext("Share video")}
        on_cancel={JS.push("close", target: @myself)}
        panel_class="w-full max-w-[30rem]"
      >
        <div class="space-y-8 text-sm text-stone-600">
          <div class="space-y-3">
            <div class="truncate font-medium text-stone-500" title={@embed.asset.name}>
              {@embed.asset.name}
            </div>
            <div
              id="share-preview"
              role="status"
              class="rounded-md bg-stone-50 ring-1 ring-inset ring-stone-200"
            >
              <div :if={@url} class="flex h-11 items-center gap-2 px-3">
                <.link
                  id="open-share"
                  href={@url}
                  target="_blank"
                  rel="noopener noreferrer"
                  class="flex min-w-0 flex-1 items-center justify-between gap-2 text-stone-600 transition hover:text-blue-600"
                  title={@url}
                >
                  <span
                    id="share-url"
                    class="select-all truncate motion-safe:transition motion-safe:duration-200 starting:blur-[3px]"
                  >{@url}</span>
                  <.icon name="hero-arrow-top-right-on-square" class="size-4 shrink-0" />
                </.link>
                <.copy_button target="share-url" />
              </div>
              <div
                :if={!@url}
                id="share-placeholder"
                class="flex h-11 select-none items-center justify-between gap-3 px-3 text-stone-400"
              >
                <span class="sr-only">{gettext("No active share link")}</span>
                <span aria-hidden="true" class="truncate">{VideoShares.origin()}/<span class="inline-block blur-[3px]">•••••••••••••••</span></span>
                <.icon name="hero-link-slash" class="size-4 shrink-0" />
              </div>
            </div>
          </div>
          <div
            :if={@access != :ok}
            id="share-notice"
            class="rounded-md bg-stone-50 p-4 text-stone-500"
          >
            <%= case @access do %>
              <% {:error, :disabled} -> %>
                {gettext("Public sharing is off for this space.")}
                <.link
                  navigate={DashboardRoutes.settings_path(@current_space) <> "#public-sharing-feature"}
                  class="text-blue-600 hover:underline"
                >{gettext("Open settings")}</.link>
              <% {:error, reason} -> %>
                {Map.get(
                  UsageLimits.restriction_copy(:share_video, reason),
                  :notice,
                  gettext("Sharing is unavailable for this space.")
                )}
            <% end %>
          </div>
          <div class="space-y-4">
            <fieldset class="space-y-2">
              <legend class="mb-2 font-medium">{gettext("Link access")}</legend>
              <p :if={@embed.playback_visibility == :private} class="text-xs text-stone-500">
                {gettext("Embeds still require a token.")}
              </p>
              <label
                :for={
                  {mode, label, detail} <- [
                    {:unshared, gettext("Not shared"), gettext("Disables the share link.")},
                    {:public, gettext("Public"), gettext("Anyone with the link.")},
                    {:password, gettext("Password protected"),
                     gettext("Anyone with the link and password.")}
                  ]
                }
                class={[
                  "flex items-start gap-3 rounded-lg border p-3",
                  if(@access == :ok, do: "cursor-pointer", else: "cursor-not-allowed opacity-50"),
                  if(@mode == mode, do: "border-blue-500 bg-blue-50/50", else: "border-stone-200")
                ]}
              >
                <input
                  type="radio"
                  name="mode"
                  id={"share-#{mode}"}
                  value={mode}
                  checked={@mode == mode}
                  disabled={@access != :ok}
                  phx-click="select"
                  phx-value-mode={mode}
                  phx-target={@myself}
                  class="mt-1 accent-blue-600"
                />
                <span class="font-medium">{label}<span class="block text-xs font-normal text-stone-500 mt-1">{detail}</span></span>
              </label>
            </fieldset>
            <form
              :if={@mode == :password}
              id="share-form"
              class="flex flex-wrap items-center justify-end gap-3"
              phx-submit="password"
              phx-target={@myself}
            >
              <div class="min-w-0 flex-1 basis-40">
                <.dash_input
                  id={"share-secret-#{@revision}"}
                  type="password"
                  name="password"
                  aria-label={gettext("Password")}
                  required
                  maxlength="128"
                  autocomplete="new-password"
                  placeholder={
                    if @saved == :password, do: "••••••••", else: gettext("Enter a password")
                  }
                />
              </div>
              <.dash_button
                type="submit"
                variant="primary"
                class="min-w-36 justify-center whitespace-nowrap"
                loading_on_submit
                loading_label={gettext("Saving…")}
              >
                {if @saved == :password, do: gettext("Update password"), else: gettext("Set password")}
              </.dash_button>
            </form>
            <p :if={@error} role="alert" class="text-red-600">{@error}</p>
          </div>
          <div class="flex justify-end">
            <.dash_button type="button" id="close-share" phx-click="close" phx-target={@myself}>
              {gettext("Close")}
            </.dash_button>
          </div>
        </div>
      </.modal>
    </div>
    """
  end
end
