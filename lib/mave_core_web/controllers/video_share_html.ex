defmodule MaveCoreWeb.VideoShareHTML do
  @moduledoc false
  use MaveCoreWeb, :html
  alias MaveCore.Embeds
  alias MaveCore.Embeds.SettingsSerializer
  alias MaveCore.VideoShares

  def watch(assigns) do
    embed = assigns.embed

    title =
      if embed, do: embed.asset.name || gettext("Video"), else: gettext("Password protected")

    media = embed && Embeds.public_player_snippet(embed)
    image = if assigns.public, do: Embeds.link_preview_image_url(embed, media.poster)
    assigns = Map.merge(assigns, %{title: title, media: media, image: image})

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
        <meta name="robots" content="noindex,nofollow" />
        <title>{@title} · mave</title>
        <meta :if={@public} property="og:title" content={@title} />
        <meta :if={@image} property="og:image" content={@image} />
        <meta :if={@image} name="twitter:card" content="summary_large_image" />
        <meta :if={@public} property="og:url" content={VideoShares.url(@embed)} />
        <style>
          * { box-sizing: border-box }
          body { margin: 0; background: #111113; color: #fafafa; font: 16px/1.5 system-ui,sans-serif; }
          main { min-height: 100svh; padding: 32px 5vw; display: grid; grid-template-columns: minmax(0, 1fr); place-items: center }
          section { width: min(100%, 1120px, max(240px, (100svh - 124px) * (var(--ratio)))); min-width: 0 }
          mave-player, mave-audio { overflow: hidden; border-radius: 12px; background-color: #000 }
          mave-audio { --mave-audio-min-height: 160px; min-height: var(--mave-audio-min-height) }
          header { display: flex; align-items: center; justify-content: space-between; gap: 20px; margin-top: 20px }
          h1 { font-size: clamp(18px, 2vw, 24px); font-weight: 550; margin: 0; letter-spacing: -.03em; overflow-wrap: anywhere }
          a { display: inline-flex; align-items: center; gap: 6px; color: #a3a3aa; font-size: 13px; white-space: nowrap; text-decoration: none }
          a:hover { color: white }
          form { width: min(100%, 380px); text-align: center }
          svg { width: 36px; margin-bottom: 16px }
          label { color: #b7b7be; display: block; margin: 8px 0 24px }
          input, button { border-radius: 8px; padding: 13px 16px; width: 100%; font: inherit }
          input { border: 1px solid #494950; background: #222226; color: white }
          button { color: #111; background: #fff; border: 0; font-weight: 600; cursor: pointer; margin: 12px 0 28px }
          button:hover { background: #ddd }
          p { color: #fca5a5; margin: 10px 0 0 }
          @media (max-width: 600px) and (orientation: portrait) {
            main {
              --top: max(16px, env(safe-area-inset-top));
              --bottom: max(24px, env(safe-area-inset-bottom));
              position: relative;
              padding: var(--top) 0 calc(var(--bottom) + 72px);
            }
            section { width: 100% }
            mave-player {
              max-width: calc((100svh - var(--top) - var(--bottom) - 128px) * (var(--ratio)));
              margin-inline: auto;
              border-radius: 0;
            }
            mave-audio, form { width: min(380px, 90%); max-width: 90% }
            header { justify-content: center; padding-inline: 20px; text-align: center }
            header h1 { font-size: 20px; line-height: 1.3; text-wrap: balance }
            a { position: absolute; bottom: var(--bottom); left: 50%; transform: translateX(-50%); min-height: 44px }
            button { margin-bottom: 0 }
          }
          @media (max-height: 520px) and (orientation: landscape) {
            main { padding: 8px max(16px, env(safe-area-inset-left), env(safe-area-inset-right)) max(8px, env(safe-area-inset-bottom)) }
            section { width: min(100%, max(240px, (100svh - 56px - env(safe-area-inset-bottom)) * (var(--ratio)))) }
            header { margin-top: 10px; flex-wrap: wrap; gap: 4px 16px }
            header h1 { font-size: 18px }
            form svg { display: none }
            label, button { margin-block: 8px }
          }
        </style>
      </head>
      <body>
        <main>
          <section :if={@embed} style={"--ratio: #{@media.ratio}"}>
            <.dynamic_tag
              tag_name={@media.tag}
              data-watch-player
              data-config-src={SettingsSerializer.component_config_src()}
              data-component-src={SettingsSerializer.component_src()}
              data-config={SettingsSerializer.component_config_json()}
              style={Enum.join(@media.styles, " ")}
              {[{"token", @playback_token}, {"embed", @media.id} | @media.attrs]}
            >
              <noscript>{gettext("Enable JavaScript to play this video.")}</noscript>
            </.dynamic_tag>
            <header>
              <h1>{@title}</h1><.credit />
            </header>
            <script type="module" src="./watch.js">
            </script>
          </section>
          <form :if={!@embed} id="watch-password" method="post" action={@path}>
            <input type="hidden" name="_csrf_token" value={get_csrf_token()} />
            <svg
              viewBox="0 0 24 24"
              fill="none"
              stroke="currentColor"
              stroke-width="1.5"
              aria-hidden="true"
            >
              <rect x="4" y="10" width="16" height="12" rx="3" /><path d="M7 10V7a5 5 0 0 1 10 0v3M12 15v2" />
            </svg>
            <h1>{gettext("Password protected")}</h1>
            <label for="password">{gettext("Enter the password to watch this video.")}</label>
            <input
              type="password"
              name="password"
              id="password"
              autocomplete="current-password"
              maxlength="128"
              placeholder={gettext("Password")}
              required
            />
            <p :if={@error} role="alert">{gettext("Incorrect password. Try again.")}</p>
            <button type="submit">{gettext("Watch video")}</button>
            <.credit />
          </form>
        </main>
      </body>
    </html>
    """
  end

  defp credit(assigns) do
    ~H"""
    <a href="https://www.mave.io/" rel="noreferrer">
      Powered by <img src="/images/mave-wordmark-white.svg" width="51" height="12" alt="mave" />
    </a>
    """
  end
end
