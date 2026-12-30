<a href="https://mave.io">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/mave-logo-white.svg">
    <img src="docs/images/mave-logo.svg" alt="Mave" width="183">
  </picture>
</a>

# Mave Core

### Your videos. Your storage. From upload to playback.

Mave Core is an open-source video platform with a dashboard, a programmable
encoding pipeline, an embeddable player, and built-in analytics. Upload, process,
and publish videos — with your media in S3-compatible storage that you control.

[Get started](#self-hosted-quickstart) · [Self-hosting guide](deploy/self-hosted/README.md) ·
[Contribute](CONTRIBUTING.md)

## One place for your videos

- **Manage:** organize videos into folders, invite your team, and replace a
  video without changing its public embed.
- **Publish:** resumable uploads, adaptive HLS, posters, subtitles,
  [audio description](docs/audio_description.md), and customizable player settings.
- **Switch:** [import your Vimeo library](docs/vimeo_import.md) with titles,
  folders and subtitles, and get a list of old and new embeds.
- **Integrate:** embed with web components, iframe, React, or Vue; automate
  with the video API and signed webhooks.
- **Understand:** see views, drop-off, and viewing sources in your dashboard,
  backed by your own ClickHouse instance.

<table>
  <tr>
    <td width="50%">
      <strong>Organize your videos</strong><br>
      <a href="docs/images/dashboard-library.png"><img src="docs/images/dashboard-library.png" alt="Video library with folders and the Whales, The Alps, and Craftsmanship demo videos." width="440"></a>
    </td>
    <td width="50%">
      <strong>Customize and embed</strong><br>
      <a href="docs/images/dashboard-player.png"><img src="docs/images/dashboard-player.png" alt="The Alps in the player, with appearance settings and ready-to-copy iframe embed code." width="440"></a>
    </td>
  </tr>
  <tr>
    <td width="50%">
      <strong>Understand your audience</strong><br>
      <a href="docs/images/dashboard-analytics.png"><img src="docs/images/dashboard-analytics.png" alt="Analytics with daily, monthly, and yearly view counts and viewing history. Statistics are synthetic." width="440"></a>
    </td>
    <td width="50%">
      <strong>Inspect your encoding pipeline</strong><br>
      <a href="docs/images/dashboard-flow-runs.png"><img src="docs/images/dashboard-flow-runs.png" alt="Flow runs dashboard showing successful encoding runs, throughput, queue times, and step performance." width="440"></a>
    </td>
  </tr>
</table>

## Self-hosted quickstart

You need Docker with Compose **2.24.4 or newer**. Start with 4 CPU cores,
8 GB RAM, and 20 GB free disk; allow more for your media.

From this repository:

```sh
docker compose up
```

Wait for “Mave is ready” in your terminal, then open its setup link. Your one-time
code is filled in automatically; enter your email to create your first workspace.
You can also open [localhost:4000](http://localhost:4000) and paste the code manually.
To show the welcome message again:

```sh
docker compose logs welcome
```

The first build takes a while: it includes the application, FFmpeg, and storage.
Subsequent starts reuse the build cache. Databases, media, and generated secrets live
in persistent Docker volumes; ordinary stops and restarts keep them intact.
You do not need to copy an environment file or install Elixir, Node.js, or OpenSSL.

The default installation is accessible only from your machine. First login is
immediate; configure SMTP for later email logins and team invitations, or use the
owner recovery command shown in the setup form. For development with live reload
and a local email inbox, see [Contributing](CONTRIBUTING.md#run-with-docker).

The bundle includes Core, PostgreSQL, ClickHouse, MinIO, tusd, and Caddy.
Browser components load from Mave's hosted CDN by default; no local components
build is needed, but the browser needs internet access.

See the [self-hosting guide](deploy/self-hosted/README.md) for public hosting,
HTTPS, email, ports, storage, and upgrades. The existing scripted installer is
also supported. Applications embedding Core manage their own startup configuration.

## From upload to playback

![Uploads enter a versioned encoding graph, publish media to S3-compatible storage, and reach viewers through the player. Playback events feed analytics back into the dashboard.](docs/images/video-pipeline.png)

Each upload runs through a versioned DAG: a dependency graph that inspects the
source, encodes renditions, packages HLS, and generates visual assets. Steps
record their status and outputs, making processing inspectable and retryable.
Media is published at versioned S3 paths through a player manifest.

Core uses Elixir, Phoenix, Oban, and FFmpeg. The graph fixes the workflow and
output addressing; it does not guarantee bit-for-bit identical encoding.
Contributor references are in [CONTRIBUTING.md](CONTRIBUTING.md#code-and-references).

### Customize an iframe

Append player attributes to the public iframe URL from the dashboard, for
example `player.html?color=ff6600&locale=de&controls=play+time&loop=false`.
Use `+` or `%20` for spaces and `%23` for a literal `#`. Omitted settings keep their
saved values. Each iframe reads only its own URL.

| Setting | Supported attributes |
| --- | --- |
| Playback | `autoplay` (`always`, `lazy`, `true`, `false`), `loop`, `muted`, `cache`, `quality` (`sd`, `hd`, `fhd`, `qhd`, `uhd`) |
| Appearance | `color`, `opacity`, `controls` (space-separated), `theme` (name only), `poster` (seconds, `custom` or an HTTP or HTTPS image URL) |
| Layout | `width`, `height`, `aspect-ratio` (CSS values inside the iframe) |
| Language and tracks | `locale`, `subtitles`, `active-subtitle`, `audiotracks`, `audioadjustments` |
| Audio display | `title`, `subtitle`, `type` (`line` or `wave`) |

Use `true` or `false` for boolean flags. Autoplay starts muted and depends on
browser policy. Embed IDs, tokens, external theme URLs and unknown attributes
are ignored. Only newly published player pages read these parameters. Existing
`player.html` files stay unchanged.

## Share a watch page

Set `MAVE_VIDEO_SHARE_URL` to a dedicated HTTPS origin such as
`https://watch.example.org` and route it to the Phoenix endpoint. Keep the
original Host header and disable proxy caching on that origin. In development,
the default is the local dashboard origin under `/share`.

Enable **Public sharing** under **Settings → Features**. Switching it off pauses
all watch pages in that space and preserves the per-video settings.
Open a ready video and choose **Share** from its three-dot menu.
Select **Public** to share immediately or **Not shared** to revoke the link.
Selecting **Password protected** stops public access immediately. Enter a
password and click **Set password** or press Enter to activate the protected
link. Use **Update password** to replace an existing password.
The URL uses the public embed ID and returns 404 while unshared. Sharing again
restores the same address. Pages request no indexing.
Archived videos and spaces with hotlink protection cannot use watch pages.

**Link access** and [private playback](docs/private_playback.md) are independent.
Making an embed private keeps an existing share link active once storage finishes
updating. Anyone with the embed ID can open a **Public** link. Choose
**Password protected** to require a password or **Not shared** to stop sharing.
A link password leaves the playback settings of other embeds unchanged.

## Make Core your own

See [private playback](docs/private_playback.md) for per-video access controls,
local MinIO support and deployment adapter integration.

- **Your storage:** use a compatible hosted S3 provider or run your own storage.
  MinIO is the bundled default, not a requirement. Other providers need matching
  storage, upload, and public-media configuration; see the
  [storage requirements](deploy/self-hosted/README.md#storage-compatibility).
- **Your pipeline:** choose renditions and combine built-in steps into your own
  versioned encoding pipeline through the [flow APIs](docs/flow_engine.md#api-surface).
- **Your steps:** implement `MaveCore.Flow.Step.run/2` in an Elixir module,
  register it in [StepRegistry](lib/mave_core/flow/step_registry.ex), and use it
  in your pipeline. New step implementations require rebuilding Core; see
  [contributing](CONTRIBUTING.md) for local development and tests.
- **Analytics at scale:** prepare playback sessions in bounded background batches,
  then enable the reader for selected spaces. See
  [prepared analytics operations](docs/analytics_sessions.md) for backfill,
  activation, resource budgets and capacity checks.

## Prefer managed hosting?

Self-hosting means managing your services, storage, email, capacity, updates,
and backups. If you would rather focus on your videos,
[Mave](https://www.mave.io/) offers managed hosting.

## Contributing and security

Account deletion revokes account and space access immediately. Media protection
runs asynchronously on the existing Oban `flow_low` queue, which must remain
enabled. `MaveCore.Workers.AccountDeletionWorker` processes twenty videos per
batch, records progress after each video, and retries failed attempts up to
twenty times with a five-minute limit per attempt. Until protection completes,
previously public storage URLs may still work. Monitor failed or discarded jobs
and retry them after resolving storage errors; database deletion does not imply
that storage protection has finished. Source retention remains host-controlled.

See [CONTRIBUTING.md](CONTRIBUTING.md) to develop and test locally.
Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

Copyright (c) mave.io B.V. Mave Core offers two licensing options for
Mave-authored code and documentation:

- **Open source:** [AGPL-3.0-or-later](LICENSE), the GNU Affero General Public
  License version 3 or, at your option, any later version. Commercial use,
  including hosting, is permitted subject to its source-sharing and other terms.
- **Commercial:** a separate commercial agreement with mave.io B.V. for use or
  integration under alternative terms. [Contact us](https://www.mave.io/contact/)
  to discuss commercial licensing.

Without a separate commercial agreement, the AGPL applies. Third-party code,
media, and marks retain their own terms under either option; see
[Third-party notices](THIRD_PARTY_NOTICES.md).
