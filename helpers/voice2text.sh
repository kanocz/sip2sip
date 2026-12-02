#!/bin/bash
# Offline speech-to-text for a call recording, done by whisper.cpp on this machine.
# Prints the dialogue to stdout, one line per turn:
#   Volajici: ...
#   Volany: ...
# sip2sip records the caller on the left channel and the answering side on the
# right. Each channel is cut at its pauses and every turn is transcribed on its
# own, so the speaker and the start of a turn come from the recording, not from
# a guess. A mono file (voicemail) is all caller.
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
SILENCE_DB="${SILENCE_DB:--40}"
SILENCE_SEC="${SILENCE_SEC:-0.7}"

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

# Where a turn starts is taken from the sound, not from whisper. Whisper's own
# timestamps cannot order a dialogue: silence before a phrase is counted into
# the phrase, so a caller who waited through the announcement gets a first line
# at 0:00, and phrases with a pause between them come back as one segment.

# speech CH prints "start<TAB>end<TAB>CH" in seconds for every stretch of
# sound on a channel. Anything under 0.2 s is a click, not a word.
speech() {
    ffmpeg -nostdin -hide_banner -i "$TMP/$1.wav" \
        -af "silencedetect=noise=${SILENCE_DB}dB:d=$SILENCE_SEC" -f null - 2>&1 |
    awk -v OFS='\t' -v ch="$1" -v dur="$DURATION" -v from=0 '
        /silence_start: / { sub(/.*silence_start: /, ""); if ($1 - from >= 0.2) print from, $1 + 0, ch; quiet = 1 }
        /silence_end: /   { sub(/.*silence_end: /, ""); from = $1 + 0; quiet = 0 }
        END { if (!quiet && dur - from >= 0.2) print from, dur, ch }'
}

{ read -r CHANNELS; read -r DURATION; } < <(ffprobe -v error -select_streams a:0 \
    -show_entries stream=channels:format=duration -of csv=p=0 "$WAV")
[ "$CHANNELS" -ge 2 ] && LAST=1 || LAST=0

# Cut every turn into a file of its own, t-START_MS-CH.wav. Stretches of one
# speaker that the other side did not interrupt stay together as one turn, so
# whisper hears whole sentences. 0.2 s of margin keeps soft word onsets.
for ch in $(seq 0 $LAST); do
    # whisper wants 16 kHz mono 16-bit; the recording is 8 kHz
    ffmpeg -nostdin -loglevel error -y -i "$WAV" -af "pan=mono|c0=c$ch" -ar 16000 -c:a pcm_s16le "$TMP/$ch.wav"
    speech "$ch"
done | sort -n | awk -v OFS='\t' '
    function flush() { if (ch != "") { s = (s > 0.2 ? s - 0.2 : 0); printf "%09d\t%.3f\t%.3f\t%s\n", s * 1000, s, e + 0.2, ch } }
    NR > 1 && $3 == ch { if ($2 > e) e = $2; next }
    { flush(); s = $1; e = $2; ch = $3 }
    END { flush() }' |
while IFS=$'\t' read -r ms s e ch; do
    ffmpeg -nostdin -loglevel error -y -ss "$s" -to "$e" -i "$TMP/$ch.wav" "$TMP/t-$ms-$ch.wav"
done

TURNS=("$TMP"/t-*.wav)
[ -f "${TURNS[0]}" ] || exit 0  # silence only

# One run over all turns: the model is loaded once. Each turn gets NAME.wav.json.
# -sns suppresses non-speech tokens; the VAD model, if set, drops turns that
# are a tone or noise, where whisper otherwise invents text. whisper reports
# its progress on stderr even with -np: show that only when it fails.
"$WHISPER_BIN" -m "$WHISPER_MODEL" -l "$WHISPER_LANG" -np -sns -oj \
    ${WHISPER_VAD_MODEL:+--vad -vm "$WHISPER_VAD_MODEL"} \
    "${TURNS[@]}" > /dev/null 2> "$TMP/whisper.log" || { cat "$TMP/whisper.log" >&2; exit 1; }

# The file name says when the turn starts and whose it is. Empty phrases and
# sound tags such as [BLANK_AUDIO] or (hudba) are dropped.
jq -r --arg caller "$CALLER_LABEL" --arg callee "$CALLEE_LABEL" '
    (input_filename | capture("t-(?<ms>[0-9]+)-(?<ch>[01])\\.wav\\.json$")) as $f
    | .transcription[]
    | [($f.ms | tonumber) + .offsets.from, (if $f.ch == "0" then $caller else $callee end),
       (.text | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; ""))]
    | select(.[2] != "" and (.[2] | test("^[\\[(].*[\\])]$") | not))
    | @tsv' "$TMP"/t-*.json |
sort -s -n -t "$(printf '\t')" -k1,1 | awk -F '\t' '
    # Consecutive phrases of one speaker go on one line
    $2 == prev { printf " %s", $3; next }
    { if (NR > 1) print ""; printf "%s: %s", $2, $3; prev = $2 }
    END { if (NR) print "" }'
