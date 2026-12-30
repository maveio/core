ARG FFMPEG_VERSION=9.1

FROM golang:1.27.5-alpine3.25 AS app-build
WORKDIR /src
# Use the same build settings for every step, so Go compiles its packages once.
ENV CGO_ENABLED=0 GOFLAGS=-trimpath
COPY go.mod *.go ./
COPY assets/play.png ./assets/play.png
# The final image runs this test binary against its bundled FFmpeg.
RUN go vet ./... \
    && go test -c -o /out/encoder.test \
    && go build -ldflags="-s -w -buildid=" -o /out/encoder .

FROM app-build AS broker-build
COPY sandbox/broker /broker
WORKDIR /broker
RUN go build -o /mave-media-broker .

FROM alpine:3.23 AS sandbox-build
RUN apk add --no-cache build-base linux-headers libseccomp-dev
COPY sandbox/media_sandbox.c /src/media_sandbox.c
COPY sandbox/network.c /src/network.c
RUN cc -O2 -Wall -Wextra -Werror -D_FORTIFY_SOURCE=2 -fstack-protector-strong \
      /src/media_sandbox.c -lseccomp -o /mave-media-sandbox \
    && cc -O2 -Wall -Wextra -Werror -fPIC -shared /src/network.c -pthread -o /mave-media-network.so

FROM alpine:3.23 AS ffmpeg-build
ARG FFMPEG_VERSION
ARG FFMPEG_SHA256=1a4d394ae63d190a526cd052eb4415c156b5c5e2df37efab41a7de0b8fde2433
RUN apk add --no-cache \
      build-base \
      curl \
      dav1d-dev \
      lame-dev \
      libwebp-dev \
      mimalloc2 \
      nasm \
      openssl-dev \
      perl \
      pkgconf \
      svt-av1-dev \
      x264-dev \
      x265-dev \
      xz \
      zlib-dev
WORKDIR /src/ffmpeg
# Alpine's own allocator makes the compiler about a third slower.
# The release host can reset Alpine curl connections; keep downloads retryable.
RUN curl --http1.1 --retry 5 --retry-all-errors --retry-delay 2 \
      --retry-max-time 180 --connect-timeout 20 --max-time 120 \
      -fsSLo /tmp/ffmpeg.tar.xz \
      "https://ffmpeg.org/releases/ffmpeg-${FFMPEG_VERSION}.tar.xz" \
    && echo "${FFMPEG_SHA256}  /tmp/ffmpeg.tar.xz" | sha256sum -c - \
    && tar -xJf /tmp/ffmpeg.tar.xz --strip-components=1 \
    && ./configure \
      --prefix=/opt/ffmpeg \
      --disable-debug \
      --disable-doc \
      --disable-ffplay \
      --enable-gpl \
      --enable-version3 \
      --enable-libdav1d \
      --enable-libmp3lame \
      --enable-libsvtav1 \
      --enable-libwebp \
      --enable-libx264 \
      --enable-libx265 \
      --enable-openssl \
    && LD_PRELOAD=/usr/lib/libmimalloc.so.2 make -j"$(getconf _NPROCESSORS_ONLN)" \
    && make install

# Hold only the installed files, so a cached build does not need the toolchain layers.
FROM scratch AS ffmpeg
COPY --from=ffmpeg-build /opt/ffmpeg /opt/ffmpeg

FROM alpine:3.23
ARG FFMPEG_VERSION

RUN apk upgrade --no-cache \
  && apk add --no-cache \
      ca-certificates \
      libdav1d \
      lame-libs \
      libcrypto3 \
      libssl3 \
      libstdc++ \
      libseccomp \
      libSvtAv1Enc \
      libwebp \
      libwebpmux \
      x264-libs \
      x265-libs \
      zlib \
  && sed -i -e '/^mozilla\/emSign_ECC_Root_CA_-_G3.crt$/s/^/!/' \
    -e '/^mozilla\/Comodo_AAA_Services_root.crt$/s/^/!/' /etc/ca-certificates.conf \
  && update-ca-certificates --fresh
COPY --from=ffmpeg /opt/ffmpeg /opt/ffmpeg
ENV PATH="/opt/ffmpeg/bin:${PATH}"
RUN command -v ffmpeg | grep -q '^/opt/ffmpeg/bin/ffmpeg$' \
    && ffmpeg -version | grep -Fq "ffmpeg version ${FFMPEG_VERSION}" \
    && ffmpeg -hide_banner -decoders 2>&1 | grep -q libdav1d \
    && ffmpeg -hide_banner -encoders 2>&1 | grep -q libmp3lame \
    && ffmpeg -hide_banner -encoders 2>&1 | grep -q libwebp \
    && ffmpeg -hide_banner -encoders 2>&1 | grep -q libx264 \
    && ffmpeg -hide_banner -encoders 2>&1 | grep -q libx265 \
    && ffmpeg -hide_banner -encoders 2>&1 | grep -q libsvtav1 \
    && ffmpeg -hide_banner -loglevel error \
      -f lavfi -i color=c=black:s=16x16:d=0.04 \
      -frames:v 1 -c:v libwebp -f null - \
    && ffmpeg -hide_banner -loglevel error \
      -f lavfi -i color=c=black:s=64x64:d=0.04 \
      -frames:v 1 -c:v libsvtav1 -crf 55 -svtav1-params avif=1 \
      -f avif /tmp/frame.avif \
    && test -s /tmp/frame.avif \
    && ffmpeg -hide_banner -loglevel error \
      -f lavfi -i testsrc2=size=128x72:rate=25 -t 0.2 \
      -c:v libsvtav1 -preset 12 -pix_fmt yuv420p \
      /tmp/source-av1.mp4 \
    && ffmpeg -hide_banner -loglevel error \
      -i /tmp/source-av1.mp4 -map_metadata -1 -c:v mjpeg \
      -vf 'scale=iw*sar:ih,setsar=1' -frames:v 1 \
      -strict unofficial -q:v 6 /tmp/source-av1.jpg \
    && test -s /tmp/source-av1.jpg \
    && ffmpeg -hide_banner -loglevel error \
      -i /tmp/source-av1.mp4 -map_metadata -1 -map 0:v:0 \
      -vf 'scale=iw*sar:ih,setsar=1,scale=w=128:h=128:force_original_aspect_ratio=decrease:force_divisible_by=2' \
      -c:v libx264 -preset ultrafast -crf 23 -pix_fmt yuv420p -an \
      /tmp/source-av1-h264.mp4 \
    && test -s /tmp/source-av1-h264.mp4 \
    && rm /tmp/frame.avif /tmp/source-av1.mp4 /tmp/source-av1.jpg /tmp/source-av1-h264.mp4
COPY --from=sandbox-build /mave-media-sandbox /usr/local/bin/mave-media-sandbox
COPY --from=sandbox-build /mave-media-network.so /usr/local/lib/mave-media-network.so
COPY --from=broker-build /mave-media-broker /usr/local/bin/mave-media-broker
RUN --mount=type=bind,from=app-build,source=/out/encoder.test,target=/tmp/encoder.test \
    --mount=type=bind,source=run-tests.sh,target=/tmp/run-tests.sh \
    sh /tmp/run-tests.sh /tmp/encoder.test
ENV MAVE_MEDIA_SANDBOX=required
COPY --from=app-build /out/encoder /encoder

USER 65532:65532
EXPOSE 8080
ENTRYPOINT ["/encoder"]
