#!/bin/bash
# Offline speech-to-text for a call recording, done by whisper.cpp on this machine.
# Prints the dialogue to stdout, one line per turn:
#   Volajici: ...
#   Volany: ...
# sip2sip records the caller on the left channel and the answering side on the
# right. Each channel is transcribed on its own, so the speaker of every phrase
# is known from the channel it came from. A mono file (voicemail) is all caller.
# Usage: voice2text.sh /path/to/recording.wav
# Requires: whisper-cli (whisper.cpp) with a ggml model, ffmpeg, jq
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CONF="${VOICE2TEXT_CONF:-$SCRIPT_DIR/voice2text.conf}"

# No config means transcription is not set up: print nothing, so the notify
# scripts can call this unconditionally.
[ -f "$CONF" ] || exit 0
source "$CONF"

WHISPER_BIN="${WHISPER_BIN:-whisper-cli}"
WHISPER_LANG="${WHISPER_LANG:-auto}"
CALLER_LABEL="${CALLER_LABEL:-Volajici}"
CALLEE_LABEL="${CALLEE_LABEL:-Volany}"

WAV="${1:-}"
if [ ! -f "$WAV" ]; then
    echo "Recording not found: $WAV" >&2
    exit 1
fi
if [ ! -f "${WHISPER_MODEL:-}" ]; then
    echo "WHISPER_MODEL in $CONF must point to a ggml model file" >&2
    exit 1
fi

# One transcription at a time: whisper loads the whole model and uses several
# cores, and calls can end together.
if command -v flock > /dev/null; then
    exec 9> /tmp/voice2text.lock
    flock 9
fi

TMP=$(mktemp -d /tmp/voice2text-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

# transcribe CHANNEL LABEL prints "start_ms<TAB>LABEL<TAB>text" for each phrase.
transcribe() {
    local ch="$1" label="$2"
    # whisper wants 16 kHz mono 16-bit; the recording is 8 kHz
    ffmpeg -nostdin -loglevel error -y -i "$WAV" -af "pan=mono|c0=c$ch" -ar 16000 -c:a pcm_s16le "$TMP/$ch.wav"
    # -sns suppresses non-speech tokens; the VAD model, if set, skips silence
    # and ringback, where whisper otherwise invents text. whisper reports its
    # progress on stderr even with -np: show that only when it fails.
    "$WHISPER_BIN" -m "$WHISPER_MODEL" -l "$WHISPER_LANG" -np -sns -oj -of "$TMP/$ch" \
        ${WHISPER_VAD_MODEL:+--vad -vm "$WHISPER_VAD_MODEL"} \
        -f "$TMP/$ch.wav" > /dev/null 2> "$TMP/$ch.log" || { cat "$TMP/$ch.log" >&2; return 1; }
    # Drop empty phrases and sound tags such as [BLANK_AUDIO] or (hudba)
    jq -r --arg label "$label" '.transcription[]
        | [.offsets.from, $label, (.text | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; ""))]
        | select(.[2] != "" and (.[2] | test("^[\\[(].*[\\])]$") | not))
        | @tsv' "$TMP/$ch.json"
}

CHANNELS=$(ffprobe -v error -select_streams a:0 -show_entries stream=channels -of csv=p=0 "$WAV")

{
    transcribe 0 "$CALLER_LABEL"
    if [ "$CHANNELS" -ge 2 ]; then
        transcribe 1 "$CALLEE_LABEL"
    fi
} | sort -s -n -t "$(printf '\t')" -k1,1 | awk -F '\t' '
    # Consecutive phrases of one speaker go on one line
    $2 == prev { printf " %s", $3; next }
    { if (NR > 1) print ""; printf "%s: %s", $2, $3; prev = $2 }
    END { if (NR) print "" }'
