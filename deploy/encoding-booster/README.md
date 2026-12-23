# Mave Core encoding booster

This directory contains the implementation and container image source for
Core's optional CPU and GPU encoding boosters. Keeping the request handler beside the
Core client lets their streaming contract and tests evolve together.

This integration is optional: the single-host installation processes media
locally without a booster. When enabled, a dedicated Oban queue coordinates
requests and sends independent renditions to the remote CPU service:

```text
object storage -> CPU Serverless FFmpeg -> object storage
                         ^
                         |
             Core worker (control metadata only)
```

GPU and FLAME routes remain optional deployment fallbacks, but neither is
required for the normal CPU-booster path.

The CPU image contains a static Go HTTP wrapper and a checksummed FFmpeg 9.1
source build with `libmp3lame`, `libwebp`, `libx264`, `libx265`, and
`libsvtav1`, plus `libdav1d` for software AV1 decoding. The GPU image
uses Ubuntu FFmpeg with H.264/HEVC/AV1 NVENC. Both stream the external HTTPS
source through FFmpeg. Requests receive short-lived, object-scoped multipart
URLs from Core and return newline-delimited progress and completion metadata;
the Core worker never receives or stages the media bytes.

Each multipart upload part owns its bytes until the HTTP transport releases
the request body. This requires a part-sized copy in addition to the reusable
streaming buffer, without buffering the complete video.

Short preview clips with `max_duration_seconds` between 1 and 60, and no
explicit time range, are finalized on private booster scratch with `+faststart`
before upload. This puts the complete sample index before the media data for
progressive MP4 playback, including Safari. The multipart destination and
the local scratch limit both constrain output. The scratch limit defaults to
512 MiB. For constant-quality AV1 clips, Core reserves 96 MiB per minute at
640×360, scaled by the actual output pixel count and capped duration, with
the usual bitrate estimate as a minimum. The booster allows additional
scratch for these clips using the requested long edge as both dimensions.
The maximum is 6 GiB for a 3840×3840 clip lasting 60 seconds. Provision
scratch per concurrent clip. Encoding emits heartbeats and removes scratch
on success, failure, or cancellation.

Full-length video requests and explicit time-range chunks keep streaming
fragmented MP4 output to storage while encoding, with bounded memory. Video
encoding and concatenation use a two-second fragment-duration threshold so
continuous audio is flushed even during long pauses between video frames.
This bounds fragment sample tables for sparse video with continuous audio. Long
renditions use durable, deterministic chunk objects and the `/concat` endpoint
downloads complete chunks to private booster scratch before streaming the joined
output into a remote multipart destination. Downloads use the trusted source
client with bounded retries and a combined 16 GiB source limit per request.
Core supplies each planned source duration to `/concat` so container padding
cannot shift later video chunks against the separately packaged HLS audio.
When durations are supplied, the booster copies the video packets and
re-encodes any embedded AAC tracks to remove overlaps at the cuts.
Deploy the CPU booster with support for `input_durations_seconds` before
deploying the Core client that sends it.
Each chunk must contain valid video packets, and the final packet count must
equal the sum of the input counts before the multipart upload can complete.
Chunk validation uses the concat demuxer and rejects FFmpeg error diagnostics
even when the process exits successfully. An invalid chunk is identified by
index so Core can discard just that cached object and regenerate it on the
next bounded flow retry, retaining the other completed chunks. Deploy the
updated Core client and booster together to enable this recovery behavior.
Preparation emits heartbeats and all scratch is removed on every exit path.
Provision at least that source allowance per concurrent concat request, plus
space for other work. These full-length MP4s remain fragmented; the player uses
HLS for segmented playback. HLS packaging also keeps streaming output: FFmpeg finalizes
each segment through an atomic temporary-file rename, then the booster exchanges
a short-lived scoped token for that segment's signed PUT destination. Finalized
segments are uploaded to object storage and removed from booster scratch while
FFmpeg continues; the init file and playlist are published last. This keeps
scratch bounded to in-flight segment files instead of retaining the complete HLS
package. The booster returns metadata only. Audio extraction,
poster/thumbnail/placeholder frame extraction, and audio HLS packaging use the
same direct-storage contract, so manifest-critical media never traverses or
lands on the coordinating application worker. The legacy ZIP
response remains available for rolling compatibility, but the normal Core flow
does not download or extract that bundle.

Seek-preview segments and direct-storage storyboards first download the SD H.264
source to a private temporary directory on the booster, then extract their images
from that completed local file. This avoids remote partial reads and repeated
HTTP range reads while seeking. The download
uses the trusted source client's address checks and redirect policy, makes at
most three attempts for transport failures, incomplete responses, and temporary
HTTP failures, and reports the source HTTP status without exposing signed URLs.
Each attempt has a ten-minute deadline within the request's overall timeout.
The source is limited to 8 GiB (including responses without Content-Length),
progress heartbeats continue during preparation, and scratch is removed on
success, failure, or cancellation. Provision enough booster scratch for that
bound per concurrent request. All requested thumbnails must still complete;
partial sets are not reported as successful. Outputs continue to upload directly
to object storage, and the application worker does not stage any media.

Video encoding and concatenation reject FFmpeg input errors and empty output
instead of completing a partial rendition. HLS packaging also fails on those
errors, but first attempts to resume interrupted HTTP reads and retries temporary
408/429/5xx responses, up to three retries with at most 15 seconds of retry delay.
Normal EOF is not retried. HLS sources remain streamed
so large renditions do not require holding the full source on scratch disk.
HLS reads packets sequentially without first building a fragmented-MP4 index;
HTTP range support remains enabled for interrupted-read recovery. The response
sends periodic progress heartbeats during packaging and storage uploads. A lost
response cancels the work, and cancellation logs contain elapsed time and output
counts rather than source URLs.

FFmpeg 9.1 is built from the official release tarball with its SHA-256 pinned in
the Dockerfile. The image build verifies
the release version and all required external codecs, including actual WebP
frame encoding and AV1-to-JPEG/H.264 decoding and transcoding in the final
runtime image. Both encoder image builds also run the complete Go encoder test
suite against their bundled FFmpeg. The test executable is mounted only for
the build check and is not included in the published image.

Normal video uploads asynchronously hit the CPU booster's `/warmup` endpoint
and the GPU booster's `/health` endpoint from the authorized tusd hooks. CPU
warmup deliberately uses a route other than the configured platform health
check so its held requests count toward Scaleway autoscaling. This overlaps
serverless cold start with the end of the user's upload without delaying or
rejecting the upload when warmup fails.

Serverless capacity is billed for as long as an instance runs, including while
it only holds a warmup request. Warmups are therefore limited to the hooks that
are close to the start of processing:

| Hook | Warms when |
| --- | --- |
| `pre-create` | The declared size is at most `MAVE_ENCODING_BOOSTER_WARMUP_IMMEDIATE_BYTES` (256 MiB), so the upload can finish before a progress hook reacts |
| `post-receive` | The upload's average rate since `pre-create` puts its end within `MAVE_ENCODING_BOOSTER_WARMUP_LEAD_MS` (45 seconds) |
| `post-finish` | Always, to keep capacity until the first encode request arrives |

Keep the lead time above tusd's `-progress-hooks-interval` plus the booster's
cold start; with a 20-second interval, 45 seconds starts capacity 25 to 45
seconds before a steadily progressing upload ends. An upload with a deferred
size, or one that was paused long enough to distort its average rate, is warmed
when it finishes. Each API node also holds at most
`MAVE_ENCODING_BOOSTER_WARMUP_MAX_IN_FLIGHT` warmup requests at a time (twice
`MAVE_ENCODING_BOOSTER_WARMUP_REQUESTS` by default), so overlapping hooks and
batch uploads top up the warm capacity instead of multiplying it. CPU and GPU
capacity are tracked independently. Only a granted GPU warmup calls the
configured GPU scaler, and CPU requests can start while it runs. Raise the
lead time or the ceiling when cold starts delay the first renditions; lower
them when idle instance time dominates the bill.

## H.264 quality and bitrate

Browser-facing H.264 is encoded as 8-bit 4:2:0 (`yuv420p`), including
10-bit and 4:2:2/4:4:4 sources. HLS packages these compatible renditions.
Uploaded H.264 can only bypass transcoding when inspection confirms a
Baseline, Main or High profile with 8-bit 4:2:0 pixels; missing or unsupported
format information requires transcoding. Inline sources also transcode in `auto`
mode. Local FFmpeg outputs are checked before publication. Explicit `copy` mode
is a fixture/compatibility shortcut and does not normalize input.

The H.264 ladder uses capped CRF 20 with the `faster` x264 preset. Simple scenes
can use fewer bits, while complex scenes can use more up to the rate-control
limits below. CRF is a quality target, not a promise of a particular file size
or an identical perceptual score across different videos.

| Long edge | Maximum video rate | Buffer |
| --- | --- | --- |
| 640 | 2 Mbit/s | 4 Mbit |
| 1280 | 4 Mbit/s | 8 Mbit |
| 1920 | 8 Mbit/s | 16 Mbit |
| 2560 | 12 Mbit/s | 24 Mbit |
| 3840 | 16 Mbit/s | 32 Mbit |

These are VBV limits, not strict per-segment size limits. The ladder still avoids
upscaling, keeps two-second keyframes, and publishes the same MP4 and HLS paths.
HLS copies the encoded video and advertises measured segment bandwidth when
available. Existing specialized preview codecs keep their own settings.

This changes the booster contract to `mave-production-v3`. Deploy the updated
booster before the application; it also accepts v1 and v2 requests during the
transition. Older boosters reject v3 requests. The flow contract version changes
when presets synchronize; existing published media is not re-encoded by that
sync. Validate new uploads on the target hardware before rolling out broadly.

## HEVC CPU parallelism

The CPU booster supplies x265 with an explicit thread pool based on Go's current
CPU budget (`GOMAXPROCS`). This keeps wavefront processing available when the
media sandbox prevents automatic NUMA discovery. The sandbox permissions stay
unchanged, and HEVC previews retain CRF 24, the `medium` preset and `tune=grain`.
Actual throughput depends on the input and available CPU capacity.

## Audio waveform peaks

`media.generate_audio_peaks` uses the CPU booster when enabled and shares the
background booster queue and admission limits. The `audio_peaks` operation reads
the already-transcoded audio when available, measures up to 512 amplitude buckets,
and returns at most 64 KiB of text metadata. Core validates the measurements and
publishes the existing `audio_peaks.json` and manifest waveform payload. No media
bytes are returned to the coordinating worker. Silence and opposite-phase stereo
retain the same behavior as the FLAME implementation.

This remains optional background work. A busy booster uses the normal retry path;
other errors fall back to FLAME when `fallback_enabled` is enabled. With boosters
disabled, the step runs on FLAME. Deploy the booster image with `audio_peaks`
support before the updated Core/SaaS release; an older booster rejects the new
operation and requires the configured FLAME fallback.

## Configure your deployment

Build the encoder image from this directory and deploy it on compute you
operate. The CPU client supports Scaleway IAM authentication; the GPU client
uses a bearer token. These are specific optional integrations, not a generic
serverless provisioning system.

You are responsible for endpoint access control, network reachability, capacity,
and secret management. Grant only the required invocation permission and
configure the applicable worker runtime values:

```text
MAVE_ENCODING_BOOSTER_ENABLED=true
MAVE_ENCODING_BOOSTER_ENDPOINT=https://encoding-booster.example.com
MAVE_ENCODING_BOOSTER_IAM_SECRET_KEY=<secret-management value>
MAVE_ENCODING_BOOSTER_FALLBACK_ENABLED=true
MAVE_ENCODING_BOOSTER_READINESS_CHECK_ENABLED=true
MAVE_ENCODING_BOOSTER_READINESS_TIMEOUT_MS=1500
MAVE_ENCODING_BOOSTER_WARMUP_REQUESTS=12
MAVE_ENCODING_BOOSTER_WARMUP_HOLD_MS=15000
MAVE_ENCODING_BOOSTER_WARMUP_LEAD_MS=45000
MAVE_ENCODING_BOOSTER_WARMUP_IMMEDIATE_BYTES=268435456
MAVE_ENCODING_BOOSTER_WARMUP_MAX_IN_FLIGHT=24
MAVE_ENCODING_BOOSTER_RETRY_BACKOFF_MS=250,500,1000
MAVE_ENCODING_BOOSTER_BUSY_RETRY_BACKOFF_MS=250,500,1000,2000,4000
MAVE_ENCODING_BOOSTER_RETRY_JITTER_MS=100
MAVE_GPU_ENCODING_BOOSTER_ENABLED=true
MAVE_GPU_ENCODING_BOOSTER_ENDPOINT=http://<private-vpc-ip>:8080
MAVE_GPU_ENCODING_BOOSTER_BEARER_TOKEN=<secret-management value>
MAVE_GPU_ENCODING_BOOSTER_FALLBACK_ENABLED=true
MAVE_GPU_ENCODING_BOOSTER_READINESS_CHECK_ENABLED=true
MAVE_GPU_ENCODING_BOOSTER_READINESS_TIMEOUT_MS=1000
MAVE_GPU_ENCODING_BOOSTER_RETRY_BACKOFF_MS=250,500
MAVE_GPU_ENCODING_BOOSTER_RETRY_JITTER_MS=100
```

The CPU booster container itself also needs the environment-specific callback:

```text
HLS_UPLOAD_CALLBACK_URL=https://api.example.com/internal/encoding-booster/hls-uploads
```

The callback accepts only a short-lived token signed by Core. It returns URLs
bound to the exact destination keys, content types, content lengths, and public
ACL policy; it never exposes storage credentials.

For a callback over a private network, optionally set
`HLS_UPLOAD_CALLBACK_CONNECT_ADDRESS=callback.internal:443` to the private
load-balancer hostname or private IP. Only that callback's TCP connection is
rerouted. The URL above remains HTTPS and supplies both the TLS certificate
identity and HTTP Host; certificate verification and scoped authentication remain
required. Every resolved destination must be private, redirects are refused,
and lookup/connect failures never fall back to the public address. This setting
does not change object-storage connections or untrusted media-source fetching.

Callback authorization retries network/read failures and HTTP 429/502/503/504 up
to four attempts, with 250/500/1000 ms backoff and a ten-second timeout per attempt.
Cancellation stops retries; other HTTP failures and invalid responses fail
immediately. Only the idempotent signing request is replayed, without logging its
token, response body, or signed destinations.

Scaleway owns horizontal scaling, but its concurrency threshold is not a strict
per-process admission limit. Configure the service with a threshold of one and
set `MAX_CONCURRENT_REQUESTS=1` so the encoder also rejects overlapping FFmpeg
work with a retryable `429`. Each process includes a random
`X-Mave-Booster-Instance` response header and logs the same identifier so
parallel flow outputs can be correlated with distinct serverless instances.

Every finished warmup, encode, concat, transfer and HLS request writes one
`booster-usage` log line with the instance identifier, route, HTTP status,
request duration, instance uptime and the largest peak resident set of any
media process completed for that request.

```text
booster-usage instance=4f1c2a route=encode status=200 elapsed_ms=41872 uptime_ms=96310 child_peak_memory_mb=1840
```

Serverless capacity is billed per running instance, not per request. Summing
the highest `uptime_ms` per instance approximates the billed instance time, and
the per-route durations show how much of it was work, warmup or idle. Use
`child_peak_memory_mb` across representative sources, including the largest
supported resolution, before lowering the container's memory limit. The value
is in MiB and is zero for requests without a measured media process. It
excludes other requests and does not sum concurrent processes or measure
total container memory. The line contains no URLs, object keys or parameters.

Core retries transient `429`, `500`, `502`, `503`, `504`, and transport failures using
the bounded backoff above before delegating to FLAME. Deterministic request or
FFmpeg failures are not retried.

Booster routing is latency-first. Before submitting an encode, Core can check
the executor's `/health` endpoint with a short, separately configured deadline.
A GPU pool that is still starting immediately delegates to the CPU Serverless
booster; unavailable CPU capacity immediately delegates to warm FLAME. Neither
cold start consumes the long encode request timeout. Keep the request retry
budgets short as a second guard against capacity races after a successful
readiness check.

The GPU service exposes authenticated `/drain` and `/resume` lifecycle endpoints.
Draining makes `/health` unavailable and rejects new encodes, allowing an
operator to take the instance out of service. Instance startup, shutdown, and
scaling automation are not included in this directory.

## Validate locally

Run the Go tests:

```sh
(cd deploy/encoding-booster/encoder && go test ./...)
```

Build the production architecture (the Docker build also runs the Go tests):

```sh
docker buildx build --platform linux/amd64 --load \
  --tag mave-core-encoding-booster:local \
  deploy/encoding-booster/encoder
```

Build the GPU image and verify all NVENC encoders are present:

```sh
docker buildx build --platform linux/amd64 --load \
  --file deploy/encoding-booster/encoder/Dockerfile.gpu \
  --tag mave-core-gpu-encoding-booster:local \
  deploy/encoding-booster/encoder
```

## Media processing security

Both encoder images require the shared Linux parser sandbox. The launcher clears
inherited credentials, restricts filesystem/process access and bounds resources.
A per-command broker preserves direct storage streaming and seeking while
keeping URLs/credentials outside FFmpeg and blocking its native network access.
It retries temporary read failures up to three times before returning headers,
preserving the input's authorization and exact byte range. Permanent HTTP
failures retain their status without forwarding upstream bodies or headers.
FFmpeg can reconnect to a resumable input for all codecs; inputs without range
support are not restarted midstream. Incomplete output remains a failed encode.
See [media security](../../docs/media_security.md) for kernel/runtime requirements,
Kubernetes policy, resource limits and GPU validation.
