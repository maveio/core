#!/usr/bin/env bash
# Build a local image and reuse its slow stages from an earlier run.
#
# Only the named stages are cached. Choose build-only stages, such as a compiled
# FFmpeg, so the packages in the final image are always installed fresh.
set -euo pipefail

usage='Usage: build-image.sh --context DIR [--file DOCKERFILE] [--tag IMAGE] [--target STAGE]
         [--build-arg NAME=VALUE] [--cache DIR] [--save] [CACHED_STAGE...]

  --cache DIR  Read cached stages from DIR.
  --save       Replace the cached stages in DIR after the build.

Without --tag, only the cached stages are built. They stay in the selected
builder, where a later docker compose build finds them.'

context='' file='' tag='' cache='' save=false
stages=() options=()
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --context) context=${2:?Missing value for --context}; shift 2 ;;
    --file) file=${2:?Missing value for --file}; shift 2 ;;
    --tag) tag=${2:?Missing value for --tag}; shift 2 ;;
    --target | --build-arg) options+=("$1" "${2:?Missing value for $1}"); shift 2 ;;
    --cache) cache=${2:?Missing value for --cache}; shift 2 ;;
    --save) save=true; shift ;;
    -*) printf '%s\n' "$usage" >&2; exit 2 ;;
    *) stages+=("$1"); shift ;;
  esac
done
if [[ -z "$context" || ( -z "$tag" && "${#stages[@]}" -eq 0 ) || ( "$save" = true && -z "$cache" ) ]]; then
  printf '%s\n' "$usage" >&2
  exit 2
fi

# The default builder cannot export a cache. Host networking uses the runner's
# repaired DNS instead of Docker's bridge.
builder=mave-ci
docker buildx inspect "$builder" >/dev/null 2>&1 ||
  docker buildx create --name "$builder" --driver docker-container \
    --driver-opt network=host \
    --driver-opt image=moby/buildkit:v0.35.2@sha256:806a47f64ca083ba5729962932a9a5221cce2caf09948e20e671161835091f0c \
    >/dev/null
docker buildx use "$builder"

build=(docker buildx build --progress plain --pull --file "${file:-$context/Dockerfile}"
  --build-arg "CACHE_RUN=$(date +%s%N)")
for stage in "${stages[@]}"; do
  if [[ -n "$cache" && -f "$cache/$stage/index.json" ]]; then
    build+=(--cache-from "type=local,src=$cache/$stage")
  fi
done

# Export the stages before the image needs them, because Docker only exports the
# contents it compared in the same build.
exports=()
for stage in "${stages[@]}"; do
  output=(--output type=cacheonly)
  if [[ "$save" = true ]]; then
    rm -rf "$cache/$stage.new"
    output+=(--cache-to "type=local,dest=$cache/$stage.new,mode=min,compression=zstd")
  elif [[ -n "$tag" ]]; then
    continue
  fi
  "${build[@]}" --target "$stage" "${output[@]}" "$context" &
  exports+=("$!")
done
for export in "${exports[@]}"; do
  wait "$export"
done

if [[ -n "$tag" ]]; then
  "${build[@]}" "${options[@]}" --load --tag "$tag" "$context"
fi

if [[ "$save" = true ]]; then
  for stage in "${stages[@]}"; do
    rm -rf "${cache:?}/$stage"
    mv "$cache/$stage.new" "$cache/$stage"
  done
fi
