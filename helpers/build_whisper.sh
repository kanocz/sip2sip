#!/bin/bash
# Builds whisper-cli (whisper.cpp) inside a Docker container and downloads a
# model. The host needs Docker and nothing else: no cmake, no compiler.
# The result is an ordinary binary on the host. voice2text.sh runs it directly,
# so the sip2sip service itself gets no access to Docker.
# Usage: build_whisper.sh [model] [output_dir]
#   model       tiny, base, small (default), medium, large-v3-turbo, ...
#   output_dir  default: whisper/ next to helpers/ (/opt/sip2sip/whisper)
# Run it on the machine that will do the transcription: the build is tuned to
# the CPU it runs on (-march=native).
set -euo pipefail

MODEL="${1:-small}"
OUT="${2:-$(cd "$(dirname "$0")/.." && pwd)/whisper}"

# Build on the host's own distro release, so the binary links against the libc
# and libstdc++ the host has. The steps below use apt: on a distro that is not
# Debian or Ubuntu set BASE_IMAGE to a Debian or Ubuntu release no newer than the host.
if [ -z "${BASE_IMAGE:-}" ]; then
    . /etc/os-release
    BASE_IMAGE="$ID:${VERSION_ID:?/etc/os-release has no VERSION_ID, set BASE_IMAGE}"
fi

mkdir -p "$OUT"
docker run --rm -e MODEL="$MODEL" -v "$OUT:/out" "$BASE_IMAGE" sh -euc '
    apt-get update
    apt-get install -y --no-install-recommends build-essential cmake git ca-certificates curl
    git clone --depth 1 https://github.com/ggml-org/whisper.cpp.git /src
    cd /src
    # Static whisper and ggml, no OpenMP: the binary depends on libc and libstdc++ only
    cmake -B build -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_OPENMP=OFF
    cmake --build build -j "$(nproc)" --target whisper-cli
    cp build/bin/whisper-cli /out/
    sh ./models/download-ggml-model.sh "$MODEL" /out
'

echo "Done: $OUT/whisper-cli and $OUT/ggml-$MODEL.bin"
