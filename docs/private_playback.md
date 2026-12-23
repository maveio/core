# Private playback

Videos are public by default. A configured playback adapter enables the dashboard
access menu and the API `visibility` field (`"public"` or `"private"`). The response
reports the last visibility confirmed by storage synchronization. Changing access
runs in the background: `PUT /api/v1/videos/:id` returns `202 Accepted` while the
change is pending. Poll `GET /api/v1/videos/:id` until it returns `200 OK` with the
requested visibility; it also returns `202` while pending, including on retries.
Creation, ordinary updates and already confirmed visibility retain `200 OK`.

## Using tokens

Create or update a video with `visibility: "private"` using a write-capable API key.
Sign playback JWTs on your server with a read-only space API key, using the complete
key copied from the dashboard. `sub` scopes access to a space, collection or video.
Use `exp` to set an expiry in Unix seconds; `iat` and `aud` are not required.
Without `exp`, the JWT remains valid until its signing key is revoked.

```html
<mave-player embed="YOUR_EMBED_ID" token="YOUR_PLAYBACK_TOKEN"></mave-player>
```

For a custom player, use
`/api/v1/playback/media/{public_embed_id}/playlist.m3u8?token=YOUR_PLAYBACK_TOKEN`,
or the optional media hostname below. Other media files use the same base path.
Media routes also accept `Authorization: Bearer YOUR_PLAYBACK_TOKEN`.
Playlists, captions, storyboards and images use the same authorization. Child
playlists retain the JWT; media files use temporary signed storage URLs, valid
for at most 24 hours and no longer than the token's remaining lifetime.

Authorize viewers before issuing tokens. Keep API keys on the server and exclude
tokens and signed URLs from logs. Issued storage URLs remain usable until expiry.

Dashboard previews receive an automatic 24-hour token and refresh it before expiry.
Overview thumbnails also use signed URLs, with five minutes of private browser
caching. Private iframe snippets are omitted because they cannot pass a token.

## Watch pages

Private videos start without a [watch page](../README.md#share-a-watch-page).
When sharing is enabled, the page grants temporary access to that video through
the player. A password-protected page waits for a successful unlock. Ordinary
embeds still need their own playback token. The watch URL contains no token.

Watch tokens last at most four hours. Reloading a password-protected page does
not extend its four-hour password grant. Changing the link mode or password,
revoking the link or pausing sharing blocks new playback requests with the old
token. Already buffered media and previously signed storage URLs can still play
until the buffer runs out or those URLs expire.

Keep the watch origin and signing configuration consistent across the watch
and playback servers. Watch pages return 404 during a visibility change and
resume with the same link settings after storage confirms the change. Before
upgrading, review any existing links on private videos. Previously unavailable
links will follow their saved sharing settings.

## Storage adapters

Configure `:mave_core, :playback_adapter` with a module implementing
`MaveCore.Playback.Adapter`. It must protect existing and future objects, purge
cached public copies and verify access before reporting success. Domain/CORS
synchronization must preserve these policies. The optional `token_endpoint/0`
callback selects the Phoenix endpoint used to sign dashboard tokens.

Ordinary Scaleway bucket synchronization updates CORS without installing a
bucket-wide public-read policy when hotlink protection is disabled. Object ACLs
and existing bucket policies remain in effect. Private-playback adapters still
maintain their explicit access policies for protected media.

On storage configured for ACL-based playback, Core stages media objects with
private ACLs, including direct encoder uploads. Completed writes are granted
public read only while the matching embed is active and publicly playable.
Visibility changes and soft deletion serialize with that publication check.
An ACL-based adapter must still update existing object ACLs and purge cached
media on visibility changes.

Development includes a MinIO adapter without a CDN. The standalone development
Compose stack exposes its API on loopback port 9000 (`MAVE_MINIO_API_PORT` can
change this). For other local setups, set `MAVE_PLAYBACK_STORAGE_ENDPOINT` to the
browser-reachable MinIO endpoint; signatures must use that exact endpoint.

## Optional media hostname

Set `MAVE_PLAYBACK_ORIGIN=https://signed.example.com` to serve private media at:

```text
https://space-{space_hash}.signed.example.com/{embed_hash}/playlist.m3u8?token=JWT
```

Point wildcard DNS at the application and use TLS for `*.signed.example.com`.
This host serves only media GET/HEAD and CORS preflight requests. The API’s existing
`poster_image` field and component `cdn.playback_endpoint` settings use it automatically. Leaving it unset
uses `/api/v1/playback/media/{public_embed_id}/...`; those routes remain available
when a media hostname is configured. Do not enable shared caching on these routes.
