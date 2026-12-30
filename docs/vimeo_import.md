# Import from Vimeo

Members can copy the library of their own Vimeo account into a space. The import
keeps titles, folders and the subtitles they supplied, and produces a CSV file
that maps every old embed to its replacement. Nothing changes on Vimeo.

The option appears under **Create** once Vimeo is configured.

## Configure

1. Create an app in the [Vimeo developer site](https://developer.vimeo.com/apps).
   Choose **Yes** when it asks whether people besides you can access the app.
2. Add `<MAVE_DOMAIN>/imports/vimeo/callback` as a callback URL.
3. Set `VIMEO_CLIENT_ID` and `VIMEO_CLIENT_SECRET`, then restart Mave.

Members connect through OAuth with the `private` and `video_files` scopes. Vimeo
only shares video files with accounts on a plan that includes file access.

## What happens to a video

| On Vimeo | In Mave |
| --- | --- |
| Public, unlisted or embed only | Public |
| Private, password protected or limited to people | Private, or left out when the space has no [private playback](private_playback.md) |
| Limited to chosen websites | Public. The review page counts these, because Mave does not copy the restriction |
| Not finished processing, or without a file that Vimeo shares | Left out |
| Subtitles supplied by the member | Copied. They replace automatic subtitles for that video |
| Automatic transcripts | Left out |

The normal limits for videos and file size apply. An import pauses when the space
cannot create more videos, and continues where it stopped.

The CSV lists the access of every video. Embeds of private videos need a
[playback token](private_playback.md#using-tokens).

A later import only copies videos that are new or that failed before.

## Access to Vimeo

The access token is stored encrypted with `SECRET_KEY_BASE`. Mave removes it and
asks Vimeo to revoke it when an import completes, when a member disconnects, and
after 30 days when nobody finishes the import.

Files are copied five at a time, straight from the addresses that Vimeo returns.
Those addresses expire, so Mave requests a new one just before copying each video.
