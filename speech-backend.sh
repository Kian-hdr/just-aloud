#!/bin/bash
# Speech synthesis for the menu-bar app.
# Source only: caller owns settings, validation, output lifecycle and cancellation.

start_tts_daemon() {
    local PY="$1"
    "$PY" "$TTS_SERVER_SCRIPT" </dev/null >> "$LOG_FILE" 2>&1 &
    local daemon_pid=$!
    # Wait for socket to appear (model loading can take 5-30s)
    local i=0
    while [ $i -lt 60 ]; do
        [ -S "$TTS_SOCK" ] && return 0
        if ! kill -0 "$daemon_pid" 2>/dev/null; then
            # Our daemon exited.  Two possibilities:
            #  a) Lock conflict — another daemon is running (exit 0).
            #     Its socket may not exist yet (still loading model).
            #  b) Real error (exit non-zero) — no daemon available.
            wait "$daemon_pid" 2>/dev/null
            local daemon_exit=$?
            if [ "$daemon_exit" -eq 0 ]; then
                # Lock conflict: wait for the other daemon's socket.
                while [ $i -lt 60 ]; do
                    [ -S "$TTS_SOCK" ] && return 0
                    sleep 0.5
                    i=$((i + 1))
                done
            fi
            return 1
        fi
        sleep 0.5
        i=$((i + 1))
    done
    return 1  # timed out
}

tts_daemon_request() {
    local text_json voice="${_VOICE:-bf_lily}" speed="${_SPEED:-1.00}" lang="${_LANG:-b}"
    text_json=$(json_encode "$TEXT")
    local req="{\"text\":${text_json},\"voice\":\"${voice}\",\"speed\":\"${speed}\",\"lang_code\":\"${lang}\"}"
    # nc -U on macOS silently drops responses from Unix sockets.
    # Use a python one-liner for reliable socket I/O (one fork, same as nc).
    local resp
    resp=$("$VENV_PYTHON" -c "
import os,socket,sys
s=socket.socket(socket.AF_UNIX,socket.SOCK_STREAM)
s.settimeout(float(os.environ.get('JUST_ALOUD_REQUEST_TIMEOUT', '120')))
s.connect(sys.argv[1])
s.sendall(sys.argv[2].encode()+b'\n')
d=b''
while True:
    c=s.recv(4096)
    if not c:break
    d+=c
    if b'\n' in d:break
s.close()
sys.stdout.write(d.decode().strip())
" "$_SOCK" "$req" 2>/dev/null) || return 1
    # Parse audio_file from JSON response with bash string ops.
    # Python json.dumps adds a space after ":", so strip it.
    local audio_file="${resp#*\"audio_file\":}"
    audio_file="${audio_file# }"
    audio_file="${audio_file#\"}"
    audio_file="${audio_file%%\"*}"
    if [ -n "$audio_file" ] && [ -f "$audio_file" ]; then
        printf '%s' "$audio_file"
    else
        local msg="${resp#*\"message\":}"
        msg="${msg# }"
        msg="${msg#\"}"
        msg="${msg%%\"*}"
        printf '%s\n' "${msg:-daemon error}" >&2
        return 1
    fi
}

run_local_tts() {
    _GENERATED_WITH_V3=false
    local PY="${VENV_PYTHON}"
    if [ ! -x "$PY" ]; then
        echo "venv python not found at $PY" >> "$LOG_FILE" 2>/dev/null
        return 1
    fi
    {
        printf "\n[%s] run_local_tts\n" "$(date '+%Y-%m-%d %H:%M:%S')"
        echo "PY=$PY  VOICE=${LOCAL_VOICE:-bf_lily}  SPEED=$LOCAL_SPEED"
    } >> "$LOG_FILE" 2>/dev/null

    # Run a daemon request in background so `wait` is interruptible by SIGTERM
    # (same pattern as curl — bash 3.2 defers signals during foreground $()).
    # Sets caller's `audio_file` on success via dynamic scoping.
    _daemon_request_bg() {
        local _req_out
        _req_out=$(mktemp "${TMPDIR:-/tmp/}just-aloud_req_XXXXXXXXXX") || return 1
        _SOCK="$TTS_SOCK" _VOICE="${LOCAL_VOICE:-bf_lily}" \
            _SPEED="$LOCAL_SPEED" _LANG="${LOCAL_VOICE:0:1}" \
            tts_daemon_request > "$_req_out" 2>> "$LOG_FILE" &
        _DAEMON_PID=$!
        wait "$_DAEMON_PID" 2>/dev/null
        [ $? -eq 0 ] && audio_file=$(cat "$_req_out" 2>/dev/null)
        _DAEMON_PID=""
        rm -f "$_req_out"
    }

    local audio_file=""

    if [ "${JUST_ALOUD_STRICT_GENERATION:-0}" = "1" ]; then
        if [ ! -S "$TTS_SOCK" ]; then
            # The shared daemon must survive cancellation of this job group.
            "$PY" -c 'import subprocess,sys; subprocess.Popen([sys.argv[1],sys.argv[2]],stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,start_new_session=True)' "$PY" "$TTS_SERVER_SCRIPT" || return 1
            local ready=0
            while [ "$ready" -lt 120 ] && [ ! -S "$TTS_SOCK" ]; do
                sleep 0.5
                ready=$((ready + 1))
            done
        fi
        [ -S "$TTS_SOCK" ] || return 1
        _daemon_request_bg
        [ -n "$audio_file" ] && [ -s "$audio_file" ] || return 1
        TMP_FILE="$audio_file"
        TMP_DIR="$(dirname "$audio_file")"
        return 0
    fi

    # Attempt 1: connect to existing daemon
    if [ -S "$TTS_SOCK" ]; then
        _daemon_request_bg
    fi

    # Attempt 2: start daemon and retry
    if [ -z "$audio_file" ] || [ ! -s "$audio_file" ]; then
        if start_tts_daemon "$PY" 2>> "$LOG_FILE"; then
            _daemon_request_bg
        fi
    fi

    # Success via daemon
    if [ -n "$audio_file" ] && [ -s "$audio_file" ]; then
        TMP_FILE="$audio_file"
        TMP_DIR="$(dirname "$audio_file")"
        echo "daemon: $audio_file" >> "$LOG_FILE" 2>/dev/null
        return 0
    fi

    # Fallback: direct invocation (cold start, slow but reliable)
    echo "daemon unavailable, falling back to direct invocation" >> "$LOG_FILE" 2>/dev/null
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp/}just_aloud_tts_XXXXXXXXXX")
    (cd "$TMP_DIR" && "$PY" -m mlx_audio.tts.generate \
        --model mlx-community/Kokoro-82M-bf16 \
        --text "$TEXT" \
        --voice "${LOCAL_VOICE:-bf_lily}" \
        --speed "$LOCAL_SPEED" \
        --lang_code "${LOCAL_VOICE:0:1}" \
        --file_prefix just-aloud \
        --audio_format wav \
        --join_audio 2>> "$LOG_FILE") &
    _DAEMON_PID=$!
    wait "$_DAEMON_PID" 2>/dev/null
    _DAEMON_PID=""
    TMP_FILE="$TMP_DIR/just-aloud.wav"
    [ -s "$TMP_FILE" ]
}

resolve_macos_voice() {
    _MACOS_RESOLVED_VOICE="$MACOS_VOICE"
    if [ -n "$_MACOS_RESOLVED_VOICE" ] || [ -z "$JUST_ALOUD_LANGUAGE" ]; then
        return 0
    fi
    # Query the installed registry only once per run. Prefer familiar system
    # voices and preserve the complete display name, including variant suffixes.
    local native_say="${JUST_ALOUD_SAY_BIN:-/usr/bin/say}"
    _MACOS_RESOLVED_VOICE=$("$native_say" -v '?' 2>/dev/null | LC_ALL=C awk -v language="$JUST_ALOUD_LANGUAGE" '
        match($0, /[[:space:]][a-z][a-z]_[A-Z][A-Z][[:space:]]+#/) {
            if (substr($0, RSTART + 1, 2) != language) next
            voice = substr($0, 1, RSTART - 1)
            sub(/[[:space:]]+$/, "", voice)
            if (first == "") first = voice
            if ((language == "en" && voice == "Samantha") ||
                (language == "de" && voice ~ /^Anna([[:space:]]|$)/)) {
                print voice
                found = 1
                exit
            }
        }
        END { if (!found && first != "") print first }
    ')
    [ -n "$_MACOS_RESOLVED_VOICE" ] || [ "$SPEECH_LANGUAGE" = "auto" ]
}

run_macos_tts() {
    local native_say="${JUST_ALOUD_SAY_BIN:-/usr/bin/say}"
    TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp/}just_aloud_tts_XXXXXXXXXX") || return 1
    TMP_FILE="$TMP_DIR/just-aloud.wav"
    local voice_args=()
    if [ -n "$_MACOS_RESOLVED_VOICE" ]; then voice_args=(-v "$_MACOS_RESOLVED_VOICE"); fi
    # Keep selected text out of process arguments and use the normal playback
    # queue for pause, seek, speed and optional export.
    "$native_say" "${voice_args[@]}" -o "$TMP_FILE" --file-format=WAVE \
        --data-format=LEI16@24000 -f - <<< "$TEXT" > /dev/null 2>&1 &
    _DAEMON_PID=$!
    local say_exit
    wait "$_DAEMON_PID"
    say_exit=$?
    _DAEMON_PID=""
    [ "$say_exit" -eq 0 ] && [ -s "$TMP_FILE" ]
}

resolve_custom_provider() {
    local base="${_CONFIG_DIR%/}"
    [[ "$base" = /* && "$CUSTOM_PROVIDER_ID" =~ ^[a-z0-9][a-z0-9-]{0,47}$ ]] || return 1
    [ -d "$base" ] && [ -O "$base" ] && [ ! -L "$base" ] || return 1
    base=$(cd -P -- "$base" && /bin/pwd -P) || return 1
    local registry="$base/providers"
    local directory="$registry/$CUSTOM_PROVIDER_ID"
    local entry="$directory/synthesize"
    local path
    for path in "$registry" "$directory"; do
        [ -d "$path" ] && [ -O "$path" ] && [ ! -L "$path" ] || return 1
    done
    [ -f "$entry" ] && [ -x "$entry" ] && [ -O "$entry" ] && [ ! -L "$entry" ] || return 1
    _CUSTOM_PROVIDER_EXEC="$entry"
}

run_custom_tts() {
    local temp_root="${TMPDIR:-/tmp}" created
    created=$(/usr/bin/mktemp -d "${temp_root%/}/just_aloud_custom_XXXXXXXXXX") || return 1
    TMP_DIR="$created"
    TMP_DIR=$(cd -P -- "$created" && /bin/pwd -P) || { TMP_DIR="$created"; return 1; }
    TMP_FILE="$TMP_DIR/speech.wav"
    local input="$TMP_DIR/sentence"
    (umask 077; printf '%s' "$TEXT" > "$input") || return 1
    (
        cd -- "${_CUSTOM_PROVIDER_EXEC%/*}" || exit 1
        exec /usr/bin/env -i HOME="$HOME" PATH=/usr/bin:/bin TMPDIR="$TMP_DIR" LANG=en_US.UTF-8 \
            "$_CUSTOM_PROVIDER_EXEC" --output "$TMP_FILE" --language "$SPEECH_LANGUAGE"
    ) < "$input" > /dev/null 2>&1 &
    _DAEMON_PID=$!
    local provider_exit
    wait "$_DAEMON_PID"
    provider_exit=$?
    _DAEMON_PID=""
    /bin/rm -f -- "$input"
    [ "$provider_exit" -eq 0 ] && [ -f "$TMP_FILE" ] && [ -O "$TMP_FILE" ] &&
        [ ! -L "$TMP_FILE" ] && [ -s "$TMP_FILE" ] || return 1
    LC_ALL=C /usr/bin/afinfo "$TMP_FILE" 2>/dev/null |
        /usr/bin/grep -q '^File type ID:[[:space:]]*WAVE[[:space:]]*$'
}

json_encode() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    s="${s//$'\n'/\\n}"
    s="${s//$'\r'/\\r}"
    s="${s//$'\t'/\\t}"
    printf '"%s"' "$s"
}

# Wait for accepted response headers and the first complete audio frame.
# A single watcher process avoids spawning a header parser for every network tick.
watch_stream_headers() {
    /usr/bin/perl -MTime::HiRes=sleep,time -e '
        my ($raw, $curl_pid, $startup_limit) = @ARGV;
        my $deadline = time + $startup_limit;
        while (1) {
            my $headers = "";
            if (open my $fh, "<", "$raw.headers") { local $/; $headers = <$fh>; close $fh; }
            $headers =~ s/\r\n/\n/g;
            my @blocks = $headers =~ /(^HTTP\/[^\n]+\n(?:[^\n]+\n)*\n)/mg;
            if (@blocks) {
                my $last = $blocks[-1];
                if ($last =~ m{^HTTP/\S+ (\d{3})(?: |\n)}) {
                    my $status = $1;
                    if ($status == 200 &&
                        $last =~ m{^content-type:\s*(?:audio/[^\s;]+|application/octet-stream)(?:[;\s]|$)}im) {
                        # File tests use cached metadata after the first check.
                        # Refresh it explicitly on every poll while curl writes.
                        my @raw_stat = stat $raw;
                        if (@raw_stat && $raw_stat[7] >= 2) {
                            open my $ready, ">", "$raw.ready.tmp" or exit 1;
                            print $ready "OK\n"; close $ready;
                            rename "$raw.ready.tmp", "$raw.ready" or exit 1;
                            exit 0;
                        }
                    } elsif ($status >= 200) {
                        exit 1;
                    }
                }
            }
            exit 1 unless kill 0, $curl_pid;
            exit 2 if $startup_limit && time >= $deadline;
            sleep 0.01;
        }
    ' "$1" "$2" "$3"
}

run_elevenlabs_tts() {
    _GENERATED_WITH_V3=false
    [ "$MODEL_ID" != "eleven_v3" ] || _GENERATED_WITH_V3=true
    local sentence="$1"
    JSON_TEXT=$(json_encode "$sentence")
    if [ -z "$JSON_TEXT" ]; then
        return 1
    fi

    local streaming=false
    if [ "${JUST_ALOUD_PCM_STREAM:-0}" = "1" ] &&
       [ -d "${JUST_ALOUD_STREAM_DIR:-/nonexistent}" ] &&
       declare -F elevenlabs_stream_started >/dev/null; then
        streaming=true
        TMP_FILE=$(mktemp "$JUST_ALOUD_STREAM_DIR/chunk.XXXXXXXXXX")
    else
        TMP_FILE=$(mktemp "${TMPDIR:-/tmp/}just_aloud_tts_XXXXXXXXXX")
    fi
    [ -z "$TMP_FILE" ] || [ ! -f "$TMP_FILE" ] && return 1

    local code_file="${TMP_FILE}.code"
    # Keep saved preferences intact, but omit unsupported v3 speaker boost.
    local boost_json=",\"use_speaker_boost\": ${USE_SPEAKER_BOOST}"
    local speed_json=",\"speed\": ${SPEED}"
    local similarity_json="\"similarity_boost\": ${SIMILARITY_BOOST},"
    local request_stability="$STABILITY"
    if [ "$MODEL_ID" = "eleven_v3" ]; then
        boost_json=""
        speed_json=""
        similarity_json=""
        request_stability=$(/usr/bin/perl -e 'print $ARGV[0] < .25 ? 0 : $ARGV[0] < .75 ? 0.5 : 1' "$STABILITY")
    fi
    case "$ELEVENLABS_API_KEY" in *$'\n'*|*$'\r'*) return 1 ;; esac
    local header_file
    header_file=$(mktemp "${TMPDIR:-/tmp/}just_aloud_header_XXXXXXXXXX") || return 1
    _SECRET_HEADER_FILE="$header_file"
    chmod 600 "$header_file"
    printf 'xi-api-key: %s\n' "$ELEVENLABS_API_KEY" > "$header_file"
    local style_json="\"style\": ${STYLE},"
    if [ "${JUST_ALOUD_STRICT_GENERATION:-0}" = "1" ]; then
        [ "${JUST_ALOUD_OMIT_STYLE:-0}" != "1" ] || style_json=""
        [ "${JUST_ALOUD_OMIT_BOOST:-0}" != "1" ] || boost_json=""
    fi
    local language_json="" context_json=""
    case "${JUST_ALOUD_LANGUAGE:-}:$MODEL_ID" in
        de:eleven_flash_v2_5|en:eleven_flash_v2_5|de:eleven_turbo_v2_5|en:eleven_turbo_v2_5|de:eleven_v3|en:eleven_v3)
            language_json=",\"language_code\":\"${JUST_ALOUD_LANGUAGE}\"" ;;
    esac
    if [ -n "${JUST_ALOUD_PREVIOUS_TEXT:-}" ]; then
        context_json=",\"previous_text\":$(json_encode "$JUST_ALOUD_PREVIOUS_TEXT")"
    fi
    local pronunciation_json=""
    if [ -n "${PRONUNCIATION_DICTIONARY_LOCATORS:-}" ]; then
        pronunciation_json=",\"pronunciation_dictionary_locators\":${PRONUNCIATION_DICTIONARY_LOCATORS}"
    fi
    local endpoint="https://api.elevenlabs.io/v1/text-to-speech/${VOICE_ID}/stream"
    local stream_args=()
    if $streaming; then
        endpoint="${endpoint}?output_format=pcm_24000"
        stream_args=(--no-buffer --suppress-connect-headers -D "${TMP_FILE}.headers")
    fi
    curl -s -w "%{http_code}" "${stream_args[@]}" \
        --connect-timeout "${JUST_ALOUD_CONNECT_TIMEOUT:-3}" \
        --max-time "${JUST_ALOUD_REQUEST_TIMEOUT:-30}" \
        -o "$TMP_FILE" \
        -X POST \
        "$endpoint" \
        -H "@$header_file" \
        -H "Content-Type: application/json" \
        -d "{
            \"text\": ${JSON_TEXT},
            \"model_id\": \"${MODEL_ID}\"${pronunciation_json}${language_json}${context_json},
            \"voice_settings\": {
                ${similarity_json}
                ${style_json}
                \"stability\": ${request_stability}
                ${boost_json}
                ${speed_json}
            }
        }" > "$code_file" &
    _CURL_PID=$!
    local headers_ok=1
    if $streaming; then
        # Automatic only: put a deadline on first audio when a fallback is
        # available. Once audio has started, let the stream finish normally.
        local startup_limit=0 watcher_status=0
        if $_FIRST && [ "$TTS_BACKEND" = "auto" ] && [ "$FALLBACK_ENGINE" != "none" ]; then
            startup_limit=$(_validate_num STARTUP_TIMEOUT "${JUST_ALOUD_STARTUP_TIMEOUT:-6}" "6")
        fi
        watch_stream_headers "$TMP_FILE" "$_CURL_PID" "$startup_limit" &
        _STREAM_WATCH_PID=$!
        wait "$_STREAM_WATCH_PID" 2>/dev/null || watcher_status=$?
        _STREAM_WATCH_PID=""
        case "$watcher_status" in
            0) headers_ok=0 ;;
            2) kill "$_CURL_PID" 2>/dev/null || true ;;
        esac
        # Only accepted audio reaches the player. A rejected first request
        # must keep the normal credential, quota and local-fallback handling.
        [ "$headers_ok" -ne 0 ] || elevenlabs_stream_started
    fi
    wait "$_CURL_PID" 2>/dev/null
    CURL_EXIT=$?
    rm -f "$header_file"
    _SECRET_HEADER_FILE=""
    _CURL_PID=""
    HTTP_CODE=$(cat "$code_file" 2>/dev/null)
    rm -f "$code_file"
    if $streaming; then
        local result=ERROR
        if [ $CURL_EXIT -eq 0 ] && [ "$HTTP_CODE" = "200" ] && [ -s "$TMP_FILE" ]; then
            local bytes
            bytes=$(stat -f%z "$TMP_FILE")
            [ $((bytes % 2)) -ne 0 ] || result=OK
        fi
        [ "$headers_ok" -eq 0 ] || result=ERROR
        # Archive a standard WAV after download, without delaying first playback.
        # Publish terminal OK only after conversion also succeeds, so a failed
        # archive cannot race a successful DONE acknowledgement.
        if [ "$result" = OK ]; then
            "$_AUDIO_TOOL" pcm-to-wav "$TMP_FILE" "${TMP_FILE}.wav" || result=ERROR
        fi
        printf '%s\n' "$result" > "${TMP_FILE}.done.tmp"
        mv -f "${TMP_FILE}.done.tmp" "${TMP_FILE}.done"
        [ "$result" = OK ] || return 1
        TMP_FILE="${TMP_FILE}.wav"
        return 0
    fi
    [ $CURL_EXIT -eq 0 ] && [ "$HTTP_CODE" = "200" ] && [ -s "$TMP_FILE" ]
}
