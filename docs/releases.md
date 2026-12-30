# Releases

Run **Actions → Release Core** on `main` and choose **patch**, **minor** or
**major**. The first release uses `0.1.0`; later releases update `mix.exs`
automatically. Until 1.0, minor releases may include breaking changes.

The workflow tests the selected version, including a fresh self-hosted install,
then publishes its commit, tag and GitHub Release. If `main` changes during
checks, start a new run. Tags are never overwritten. Review the generated notes
for API, configuration and migration changes.

These are source releases, not Hex packages or prebuilt images. Self-hosters
can check out a release tag and use Docker Compose. Core releases do not deploy
the hosted service; consumers choose when to update their pinned Core version.

## Build cache

CI reuses compiled FFmpeg, MinIO and Elixir dependencies from earlier runs
through `.github/actions/build-image`. Docker still checks every reused step
against its sources. Never cache a stage that installs packages for the final
image: the vulnerability scan must see their current versions.

The first release after a change to FFmpeg or `mix.lock` is fast only when the
**Image security** run for that change on `main` has finished. To build without
the cache and replace it, run **Actions → Image security** on `main`. The
scheduled runs do the same twice a week.
