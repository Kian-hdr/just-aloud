#!/bin/bash
# just-aloud: Just Aloud for macOS
# Select text in any app, press your hotkey, hear it spoken.
#
# Speech engines: built-in macOS speech, ElevenLabs, Kokoro, and custom adapters.
# Automatic mode uses ElevenLabs when configured and honors the fallback setting.
#
# Requirements: afplay (built into macOS), curl (for ElevenLabs),
#   venv python at ~/.local/share/just-aloud/venv (installed by install.command)

# ── Configuration ──────────────────────────────────────────────────

# Save env vars before sourcing config (source overwrites same-named vars).
_ENV_TTS_BACKEND="${TTS_BACKEND:-}"
_ENV_LOCAL_VOICE="${LOCAL_VOICE:-}"
_ENV_LOCAL_SPEED="${LOCAL_SPEED:-}"
_ENV_FALLBACK_ENGINE="${FALLBACK_ENGINE:-}"
_ENV_MACOS_VOICE="${MACOS_VOICE:-}"
_ENV_MACOS_SPEED="${MACOS_SPEED:-}"
_ENV_CUSTOM_PROVIDER_ID="${CUSTOM_PROVIDER_ID:-}"
_ENV_CUSTOM_SPEED="${CUSTOM_SPEED:-}"
_ENV_SPEECH_LANGUAGE="${SPEECH_LANGUAGE:-}"
_ENV_SPEED="${SPEED:-}"
_ENV_PLAYBACK_SPEED="${PLAYBACK_SPEED:-}"
_ENV_SENTENCE_PAUSE="${SENTENCE_PAUSE:-}"

# Load settings written by the menu bar settings app.
_CONFIG_DIR="${JUST_ALOUD_CONFIG_DIR:-$HOME/.config/just-aloud}"
_CONFIG_DIR="${_CONFIG_DIR%/}"
_CONFIG="$_CONFIG_DIR/config"
if [ -d "$_CONFIG_DIR" ] && [ -O "$_CONFIG_DIR" ] && [ ! -L "$_CONFIG_DIR" ] &&
   [ -f "$_CONFIG" ] && [ -O "$_CONFIG" ] && [ ! -L "$_CONFIG" ]; then
    source "$_CONFIG"
fi

# Priority: environment variable > config file > hardcoded default.
TTS_BACKEND="${_ENV_TTS_BACKEND:-${TTS_BACKEND:-auto}}"
LOCAL_VOICE="${_ENV_LOCAL_VOICE:-${LOCAL_VOICE:-bf_lily}}"
FALLBACK_ENGINE="${_ENV_FALLBACK_ENGINE:-${FALLBACK_ENGINE:-macos}}"
MACOS_VOICE="${_ENV_MACOS_VOICE:-${MACOS_VOICE:-}}"
CUSTOM_PROVIDER_ID="${_ENV_CUSTOM_PROVIDER_ID:-${CUSTOM_PROVIDER_ID:-}}"
SPEECH_LANGUAGE="${_ENV_SPEECH_LANGUAGE:-${SPEECH_LANGUAGE:-auto}}"
case "$SPEECH_LANGUAGE" in auto|en|de) ;; *) SPEECH_LANGUAGE="auto" ;; esac
case "$FALLBACK_ENGINE" in macos|kokoro|none) ;; *) FALLBACK_ENGINE="macos" ;; esac

# The app supplies a permission-restricted one-use file. An empty path means
# there is no available app credential and must never trigger a Keychain query.
if [ "${JUST_ALOUD_MANAGED_KEY_FILE+x}" = x ]; then
    ELEVENLABS_API_KEY=""
    _managed_key_file="$JUST_ALOUD_MANAGED_KEY_FILE"
    _managed_key_root="${TMPDIR:-/tmp}"
    if [ "${_managed_key_file%/*}" = "${_managed_key_root%/}" ] &&
       [[ "${_managed_key_file##*/}" =~ ^just-aloud-key[.][[:xdigit:]-]{36}$ ]] &&
       [ -f "$_managed_key_file" ] && [ ! -L "$_managed_key_file" ] && [ -O "$_managed_key_file" ]; then
        IFS= read -r ELEVENLABS_API_KEY < "$_managed_key_file" || true
        /bin/rm -f -- "$_managed_key_file"
    fi
    unset JUST_ALOUD_MANAGED_KEY_FILE _managed_key_file _managed_key_root
fi

# ElevenLabs settings (loaded when needed — both "elevenlabs" and "auto" modes)
if [ "$TTS_BACKEND" = "elevenlabs" ] || [ "$TTS_BACKEND" = "auto" ]; then
    ELEVENLABS_API_KEY="${ELEVENLABS_API_KEY-$(security find-generic-password -a "just-aloud" -s "just-aloud-api-key" -w 2>/dev/null)}"
    VOICE_ID="${ELEVENLABS_VOICE_ID:-${VOICE_ID:-}}"
    MODEL_ID="${ELEVENLABS_MODEL_ID:-${MODEL_ID:-eleven_flash_v2_5}}"
    STABILITY="${STABILITY:-0.5}"
    SIMILARITY_BOOST="${SIMILARITY_BOOST:-0.75}"
    STYLE="${STYLE:-0.0}"
    USE_SPEAKER_BOOST="${USE_SPEAKER_BOOST:-true}"
fi
export -n ELEVENLABS_API_KEY

SPEED="${_ENV_SPEED:-${SPEED:-1.0}}"
PLAYBACK_SPEED="${_ENV_PLAYBACK_SPEED:-${PLAYBACK_SPEED:-1.0}}"
LOCAL_SPEED="${_ENV_LOCAL_SPEED:-${LOCAL_SPEED:-1.0}}"
MACOS_SPEED="${_ENV_MACOS_SPEED:-${MACOS_SPEED:-1.0}}"
CUSTOM_SPEED="${_ENV_CUSTOM_SPEED:-${CUSTOM_SPEED:-1.0}}"
SENTENCE_PAUSE="${_ENV_SENTENCE_PAUSE:-${SENTENCE_PAUSE:-400}}"

# ── Validate numeric config values ───────────────────────────────
# Prevents malformed JSON if config is manually edited with bad values.
_validate_num() { [[ "$2" =~ ^[0-9]*\.?[0-9]+$ ]] && echo "$2" || echo "$3"; }
SPEED=$(_validate_num SPEED "$SPEED" "1.0")
PLAYBACK_SPEED=$(_validate_num PLAYBACK_SPEED "$PLAYBACK_SPEED" "1.0")
LOCAL_SPEED=$(_validate_num LOCAL_SPEED "$LOCAL_SPEED" "1.0")
MACOS_SPEED=$(_validate_num MACOS_SPEED "$MACOS_SPEED" "1.0")
CUSTOM_SPEED=$(_validate_num CUSTOM_SPEED "$CUSTOM_SPEED" "1.0")
SENTENCE_PAUSE=$(_validate_num SENTENCE_PAUSE "$SENTENCE_PAUSE" "400")
if [ "$TTS_BACKEND" = "elevenlabs" ] || [ "$TTS_BACKEND" = "auto" ]; then
    STABILITY=$(_validate_num STABILITY "$STABILITY" "0.5")
    SIMILARITY_BOOST=$(_validate_num SIMILARITY_BOOST "$SIMILARITY_BOOST" "0.75")
    STYLE=$(_validate_num STYLE "$STYLE" "0.0")
    case "$USE_SPEAKER_BOOST" in true|false) ;; *) USE_SPEAKER_BOOST="true" ;; esac
fi

# Resolve an unconfigured Automatic engine before synthesis starts.
# The shell's historical "local" identifier still names Kokoro.
if [ "$TTS_BACKEND" = "auto" ]; then
    if [ -z "$ELEVENLABS_API_KEY" ] || [ -z "$VOICE_ID" ]; then
        case "$FALLBACK_ENGINE" in
            macos) TTS_BACKEND="macos" ;;
            kokoro) TTS_BACKEND="local" ;;
            none) TTS_BACKEND="elevenlabs" ;;
        esac
    fi
fi

# ── Toggle: stop playback if already running ───────────────────────
PID_FILE="${TMPDIR:-/tmp}/just_aloud_tts.pid"
TEXT_FILE="${TMPDIR:-/tmp}/just_aloud_text"
STATUS_FILE="${TMPDIR:-/tmp}/just_aloud_status"
if [ -f "$PID_FILE" ]; then
    OLD_PID=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$OLD_PID" ] && kill -0 "$OLD_PID" 2>/dev/null; then
        # Kill children first (curl, python, afplay) so bash can handle SIGTERM
        pkill -P "$OLD_PID" 2>/dev/null
        kill "$OLD_PID" 2>/dev/null
        # Wait for process to die (up to 0.5s, checking every 50ms)
        for _i in 1 2 3 4 5 6 7 8 9 10; do
            kill -0 "$OLD_PID" 2>/dev/null || break
            sleep 0.05
        done
        # Force-kill if still alive (e.g. stuck in subprocess)
        kill -0 "$OLD_PID" 2>/dev/null && kill -9 "$OLD_PID" 2>/dev/null
        # Only remove PID file if it still belongs to the process we killed
        # (a new instance may have started and written its PID while we waited)
        [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$OLD_PID" ] && rm -f "$PID_FILE"
        exit 0
    fi
    rm -f "$PID_FILE"  # stale PID, clean up and continue
fi

# ── Read selected text ─────────────────────────────────────────────
if [ -t 0 ]; then
    TEXT=$(pbpaste 2>/dev/null)
else
    TEXT=$(cat /dev/stdin)
    # Bash 3.2: ${TEXT//[[:space:]]/} is O(n^2) — use regex match instead
    if ! [[ "$TEXT" =~ [^[:space:]] ]]; then
        TEXT=$(pbpaste 2>/dev/null)
    fi
fi

if ! [[ "$TEXT" =~ [^[:space:]] ]]; then
    exit 0
fi

# Strip invalid Unicode (unpaired surrogates from PDFs, etc.)
TEXT=$(printf '%s' "$TEXT" | iconv -f UTF-8 -t UTF-8//IGNORE)

# ── Normalize clipboard/PDF text for TTS ──────────────────────────
# Cleans artifacts from PDF copy-paste so TTS engines read text naturally.
# Uses normalize.py (venv python + ftfy); falls back to bash sed if absent.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VENV_PYTHON="${VENV_PYTHON:-$HOME/.local/share/just-aloud/venv/bin/python3}"
NORMALIZE_SCRIPT="$SCRIPT_DIR/just-aloud-normalize.py"
[ -f "$NORMALIZE_SCRIPT" ] || NORMALIZE_SCRIPT="$SCRIPT_DIR/normalize.py"
TTS_SERVER_SCRIPT="$SCRIPT_DIR/just-aloud-tts-server.py"
[ -f "$TTS_SERVER_SCRIPT" ] || TTS_SERVER_SCRIPT="$SCRIPT_DIR/tts_server.py"
# Text cleanup works without the optional local synthesis environment.
NORMALIZE_PYTHON="$VENV_PYTHON"
if [ ! -x "$NORMALIZE_PYTHON" ]; then
    NORMALIZE_PYTHON=$(command -v python3 2>/dev/null || true)
fi
_LANGUAGE_TOOL="$SCRIPT_DIR/just-aloud-audio"
[ -x "$_LANGUAGE_TOOL" ] || _LANGUAGE_TOOL="$HOME/.local/bin/just-aloud-audio"
case "$SPEECH_LANGUAGE" in
    en|de) JUST_ALOUD_LANGUAGE="$SPEECH_LANGUAGE" ;;
    *) JUST_ALOUD_LANGUAGE=$(printf '%s' "$TEXT" | "$_LANGUAGE_TOOL" detect-language 2>/dev/null || true) ;;
esac
case "$JUST_ALOUD_LANGUAGE" in en|de) ;; *) JUST_ALOUD_LANGUAGE="" ;; esac
export JUST_ALOUD_LANGUAGE
normalize_text() {
    local result
    if [ -x "$NORMALIZE_PYTHON" ] && \
       result=$(printf '%s' "$1" | "$NORMALIZE_PYTHON" "$NORMALIZE_SCRIPT" 2>/dev/null); then
        printf '%s' "$result"
    else
        # Python unavailable -- bash-only fallback: rejoin hyphenated line-end splits
        printf '%s' "$1" | sed -e '/-$/{' -e 'N' -e 's/-\n//' -e '}'
    fi
}
TEXT=$(normalize_text "$TEXT")
# ── Locate just-aloud-audio CLI ──────────────────────────────────────
# Used for both the mute check (below) and the audio queue player (later).
_AUDIO_TOOL="$SCRIPT_DIR/just-aloud-audio"
[ -x "$_AUDIO_TOOL" ] || _AUDIO_TOOL="$HOME/.local/bin/just-aloud-audio"

# ── Mute check ────────────────────────────────────────────────────
# When launched from Just Aloud.app, the mute check is done in-process via
# CoreAudio (microseconds). JUST_ALOUD_MUTE_CHECKED=1 signals this.
# Standalone: just-aloud-audio CLI (35ms) or osascript fallback (80-500ms).
if [ "${JUST_ALOUD_MUTE_CHECKED:-}" != "1" ]; then
    if [ -x "$_AUDIO_TOOL" ]; then
        _is_muted() { "$_AUDIO_TOOL" is-muted; }
        _unmute()   { "$_AUDIO_TOOL" unmute 2>/dev/null; }
    else
        _is_muted() { osascript -e 'output muted of (get volume settings)' 2>/dev/null | grep -q 'true'; }
        _unmute()   { osascript -e 'set volume without output muted' 2>/dev/null; }
    fi
    if _is_muted; then
        mute_result=$(osascript -e 'button returned of (display dialog "Your Mac is muted." with title "Just Aloud" buttons {"Cancel", "Unmute & Play"} default button "Unmute & Play" with icon caution)' 2>/dev/null) || exit 0
        if [ "$mute_result" = "Unmute & Play" ]; then
            _unmute
        fi
    fi
fi

# Save text for live settings preview (position-aware respeak)
printf '%s' "$TEXT" > "$TEXT_FILE"

# ── Preflight checks ───────────────────────────────────────────────
if [ "$TTS_BACKEND" = "elevenlabs" ]; then
    if [ -z "$ELEVENLABS_API_KEY" ]; then
        osascript -e 'display dialog "ElevenLabs API key not found." & return & return & "Run install.command to store your key, or set the ELEVENLABS_API_KEY environment variable." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
        exit 1
    fi
    if [ -z "$VOICE_ID" ]; then
        osascript -e 'display dialog "ElevenLabs Voice ID not configured." & return & return & "Open Just Aloud Settings → Voices, or set ELEVENLABS_VOICE_ID." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
        exit 1
    fi
fi

# VENV_PYTHON is used for sentence splitting and normalization;
# split_sentences falls back to unsplit text if the venv is missing.

# ── Shared state ─────────────────────────────────────────────────
TMP_FILE=""
TMP_DIR=""
PLAY_PID=""
_CURL_PID=""
_DAEMON_PID=""
_PREV_TMP_FILE=""
_PREV_TMP_DIR=""
_AUDIO_PLAYER_PID=""
_AUDIO_PLAYING=false
_STREAM_WATCH_PID=""
_STREAM_SESSION_DIR=""
_USE_PCM_STREAM=false
_RECORDING_DIR=""
_RECORDING_COUNT=0
_RECORDING_FAILED=false
_RECORDING_GENERATION_OK=true
_GENERATED_WITH_V3=false

archive_audio() {
    [ -n "$_RECORDING_DIR" ] || return 0
    _RECORDING_COUNT=$((_RECORDING_COUNT + 1))
    local chunk="chunk-${_RECORDING_COUNT}.audio"
    if cp "$TMP_FILE" "$_RECORDING_DIR/$chunk"; then
        chmod 600 "$_RECORDING_DIR/$chunk"
        printf '%s\t%s\t%s\n' "$chunk" "${1:-0}" "${2:-$PLAYBACK_SPEED}" >> "$_RECORDING_DIR/manifest.tsv"
    else
        _RECORDING_FAILED=true
    fi
}

complete_recording() {
    [ -n "$_RECORDING_DIR" ] || return 0
    if ! $_RECORDING_FAILED && $_RECORDING_GENERATION_OK && [ "$_RECORDING_COUNT" -gt 0 ] &&
       "$_AUDIO_TOOL" check-recording "$_RECORDING_DIR" >/dev/null 2>&1; then
        touch "$_RECORDING_DIR/complete"
        rm -f "$_RECORDING_DIR/pending"
    fi
}

cleanup() {
    set +e  # bash 3.2: trap failures override exit code under set -e
    # Kill all child processes (afplay, curl, python subprocesses)
    [ -n "$_CURL_PID" ] && kill "$_CURL_PID" 2>/dev/null
    [ -z "$_STREAM_WATCH_PID" ] || { pkill -P "$_STREAM_WATCH_PID" 2>/dev/null; kill "$_STREAM_WATCH_PID" 2>/dev/null; }
    # Daemon request/direct fallback runs in a subshell — kill its children
    # (python3) first, then the subshell itself.
    [ -n "$_DAEMON_PID" ] && { pkill -P "$_DAEMON_PID" 2>/dev/null; kill "$_DAEMON_PID" 2>/dev/null; }
    [ -n "$PLAY_PID" ] && kill "$PLAY_PID" 2>/dev/null
    # Stop audio queue player (FIFOs already unlinked; close FDs to signal EOF)
    [ -n "$_AUDIO_PLAYER_PID" ] && kill "$_AUDIO_PLAYER_PID" 2>/dev/null
    exec 7>&- 2>/dev/null; exec 8<&- 2>/dev/null
    pkill -P $$ 2>/dev/null
    [ -z "${_SECRET_HEADER_FILE:-}" ] || rm -f "$_SECRET_HEADER_FILE"
    rm -f "$TMP_FILE" "$_PREV_TMP_FILE" "${TMP_FILE}.code"
    [ -n "$TMP_DIR" ] && rm -rf "$TMP_DIR"
    [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
    [ -z "$_STREAM_SESSION_DIR" ] || rm -rf "$_STREAM_SESSION_DIR"
    # Start the retention window after playback exits, including long pauses.
    if [ -n "$_RECORDING_DIR" ]; then
        if [ -f "$_RECORDING_DIR/complete" ]; then
            touch "$_RECORDING_DIR/complete"
        else
            rm -rf "$_RECORDING_DIR"
        fi
    fi
    # Only remove PID file if it's ours (another instance may have overwritten it)
    [ -f "$PID_FILE" ] && [ "$(cat "$PID_FILE" 2>/dev/null)" = "$$" ] && rm -f "$PID_FILE"
}
# EXIT: clean up on normal exit. INT/TERM: clean up AND exit immediately
# (without `exit`, bash resumes after the trap handler → script keeps running).
trap cleanup EXIT
trap 'cleanup; exit 130' INT
trap 'cleanup; exit 143' TERM

# Publish cancellable state only after cleanup is registered.
# Write our PID so the toggle can kill the entire process (not just afplay).
echo "$$" > "$PID_FILE"

# Raw generated chunks are private, temporary app-session data. They are never
# written to Downloads here and are not regenerated for export.
_RECORDING_ROOT="${JUST_ALOUD_RECORDING_ROOT:-${TMPDIR:-/tmp}/just-aloud-recordings}"
if [ "${JUST_ALOUD_DISABLE_RECORDING:-0}" != "1" ] && [ ! -L "$_RECORDING_ROOT" ] &&
   (umask 077; mkdir -p "$_RECORDING_ROOT"); then
    _RECORDING_DIR=$(mktemp -d "$_RECORDING_ROOT/recording.XXXXXXXXXX")
    if [ -n "$_RECORDING_DIR" ]; then
        chmod 700 "$_RECORDING_DIR"
        printf '%s\n' "$$" > "$_RECORDING_DIR/pending"
        printf '%s\n' "${_RECORDING_DIR##*/}" > "$_RECORDING_ROOT/.current.$$"
        mv -f "$_RECORDING_ROOT/.current.$$" "$_RECORDING_ROOT/current"
        export JUST_ALOUD_RECORDING_DIR="$_RECORDING_DIR"
    fi
fi

# Trace helper: high-resolution timestamp to stderr when JUST_ALOUD_TRACE is set.
_trace() {
    [ -n "$JUST_ALOUD_TRACE" ] || return 0
    printf 'TRACE %-16s %s\n' "$1" \
        "$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')" >&2
}

# ── Sentence splitter ────────────────────────────────────────────
# Records are offset<TAB>length<TAB>base64(UTF-8 text). Raw text must never
# occupy a line-delimited field: paragraphs and tabs are valid sentence content.
split_sentences() {
    local records
    # Capture transactionally: a crashing Python process may already have
    # printed records. Discard those before emitting the native fallback.
    if [ -x "$VENV_PYTHON" ] && records=$(printf '%s' "$1" | "$VENV_PYTHON" -c "
import base64, os, re, sys
text = sys.stdin.read()
try:
    import pysbd
    seg = pysbd.Segmenter(language=os.environ.get('JUST_ALOUD_LANGUAGE') or 'en', clean=False)
    parts = seg.segment(text)
except ImportError:
    # Protect common abbreviations: replace their period with a placeholder
    # so the sentence-boundary regex does not split on them.
    _ABR = re.compile(r'\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc)\. ')
    _p = _ABR.sub(lambda m: m.group(1) + '\x00 ', text)
    _p = re.sub(r'\b([A-Z])\. ', lambda m: m.group(1) + '\x00 ', _p)
    parts = [p.replace('\x00', '.') for p in re.split(r'(?<=[.!?])\s+', _p)]
pos = 0
for p in parts:
    p = p.strip()
    if not p:
        continue
    idx = text.find(p, pos)
    if idx == -1 or text[pos:idx].strip():
        raise ValueError('sentence segmentation omitted source text')
    encoded = base64.b64encode(p.encode('utf-8')).decode('ascii')
    print(f'{idx}\t{len(p)}\t{encoded}')
    pos = idx + len(p)
if text[pos:].strip():
    raise ValueError('sentence segmentation omitted final text')
" 2>/dev/null) && [ -n "$records" ]; then
        printf '%s\n' "$records"
    else
        # macOS includes Perl and these core modules. Keep sentence pauses
        # functional without Python, retaining every character (including the
        # whitespace between sentences) and Unicode-character offsets.
        printf '%s' "$1" | /usr/bin/perl -MEncode=decode,encode -MMIME::Base64=encode_base64 -0777 -ne '
            my $text = decode("UTF-8", $_);
            my $protected = $text;
            $protected =~ s/\b(Mr|Mrs|Ms|Dr|Prof|Sr|Jr|St|vs|etc)\. /$1 . "\0 "/ge;
            $protected =~ s/\b([A-Z])\. /$1 . "\0 "/ge;
            my $offset = 0;
            my @ends;
            while ($protected =~ /(?<=[.!?])\s+/g) { push @ends, pos($protected); }
            push @ends, length($text) unless @ends && $ends[-1] == length($text);
            for my $end (@ends) {
                my $part = substr($text, $offset, $end - $offset);
                if (length($part)) {
                    print $offset, "\t", length($part), "\t",
                          encode_base64(encode("UTF-8", $part), ""), "\n";
                }
                $offset = $end;
            }
        '
    fi
}

# Bound the first cloud request without changing sentence segmentation or wording.
# Only a long opening sentence is split, at a natural clause/word boundary.
# The optional fourth field marks a continuation, which must not add a sentence
# pause. Keep short sentences and unbreakable tokens intact for natural delivery.
cloud_startup_records() {
    /usr/bin/perl -MEncode=decode,encode -MMIME::Base64=decode_base64,encode_base64 -ne '
        if ($. != 1) { print; next; }
        chomp;
        my ($offset, $length, $encoded) = split /\t/, $_, 3;
        my $text = decode("UTF-8", decode_base64($encoded));
        my $cut = 0;
        if (length($text) > 180) {
            my $prefix = substr($text, 0, 140);
            # Prefer a clause ending, retaining its exact following whitespace.
            while ($prefix =~ /[,;:\x{2013}\x{2014}\x{3001}\x{ff0c}\x{ff1b}\x{ff1a}]\s+/g) {
                $cut = pos($prefix) if pos($prefix) >= 60;
            }
            if (!$cut) {
                while ($prefix =~ /\s+/g) {
                    $cut = pos($prefix) if pos($prefix) >= 80;
                }
            }
            # Do not split inside a whitespace run cut off by the preview.
            $cut++ while $cut && $cut < length($text) && substr($text, $cut, 1) =~ /\s/;
        }
        if ($cut && $cut < length($text)) {
            my $first = substr($text, 0, $cut);
            my $rest = substr($text, $cut);
            print $offset, "\t", length($first), "\t", encode_base64(encode("UTF-8", $first), ""), "\n";
            print $offset + $cut, "\t", length($rest), "\t", encode_base64(encode("UTF-8", $rest), ""), "\t1\n";
        } else {
            print $_, "\n";
        }
    '
}

decode_sentence() {
    local decoded
    # A sentinel protects trailing newlines from command substitution stripping.
    decoded=$(printf '%s' "$1" | /usr/bin/base64 -D && printf '.') || return 1
    _SENTENCE=${decoded%.}
}

sentence_decode_failed() {
    _RECORDING_GENERATION_OK=false
    printf '%s\n' 'Just Aloud: could not decode speech text; generation stopped.' >&2
    osascript -e 'display dialog "Could not decode the speech text. Generation stopped before completion." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
    exit 1
}

# ── Local TTS helper ────────────────────────────────────────────
# Generates audio using mlx-audio / Kokoro. Sets TMP_FILE on success.
# Returns 0 on success, 1 on failure.
#
# Uses a persistent TTS daemon (tts_server.py) that keeps the model in
# memory for near-instant response.  Falls back to direct invocation if
# the daemon is unavailable.

LOG_FILE=/dev/null
TTS_SOCK="${TTS_SOCK:-$HOME/.local/share/just-aloud/tts.sock}"
source "$SCRIPT_DIR/speech-backend.sh"

# ── Play audio helper ──────────────────────────────────────────
# Starts playback in the background. Call wait_audio before the next play_audio.
# This overlap lets the next sentence generate while the current one plays.
playback_failed() {
    _RECORDING_GENERATION_OK=false
    printf '%s\n' 'Just Aloud: audio playback failed; speech stopped before completion.' >&2
    osascript -e 'display dialog "Audio playback failed. Speech stopped before all text was played. Please try again." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
    exit 1
}

play_audio() {
    local _playback_rate="${4:-$PLAYBACK_SPEED}"
    if $_GENERATED_WITH_V3; then
        _playback_rate=$(/usr/bin/perl -e 'printf "%.6f", $ARGV[0] * $ARGV[1]' "$SPEED" "$PLAYBACK_SPEED")
    fi
    archive_audio "${3:-0}" "$_playback_rate"
    local _epoch_int=$(( ${_BASE_EPOCH%%.*} + SECONDS - _BASE_SECONDS ))
    local _epoch="${_epoch_int}.${_BASE_EPOCH#*.}"
    if [ -n "$_AUDIO_PLAYER_PID" ]; then
        # Fast path: queue player (near-zero inter-sentence gap + configurable pause)
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$TMP_FILE" "$_epoch" "${1:-0}" "${2:-0}" "$STATUS_FILE" "${3:-0}" "$_playback_rate" >&7
        if ! read -r _duration <&8 || ! [[ "$_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
            playback_failed
        fi
        _AUDIO_PLAYING=true
    else
        # Fallback: afplay (when just-aloud-audio is unavailable)
        local duration
        if [[ "$TMP_FILE" == *.wav ]]; then
            duration=$(wav_duration "$TMP_FILE" 2>/dev/null)
        fi
        [ -z "$duration" ] && duration=$(afinfo "$TMP_FILE" 2>/dev/null | awk '/estimated duration/{print $3}')
        printf '%s\n%s\n%s\n%s\n' "$_epoch" "${duration:-0}" "${1:-0}" "${2:-0}" > "$STATUS_FILE"
        if [ "${3:-0}" -gt 0 ] 2>/dev/null; then
            /usr/bin/perl -e 'select undef, undef, undef, $ARGV[0] / 1000' "${3:-0}"
        fi
        afplay -r "$_playback_rate" -q 1 "$TMP_FILE" &
        PLAY_PID=$!
    fi
}

# Called once the response has accepted audio and at least one PCM frame.
# Keep generation overlapping the preceding sentence, then hand the growing PCM
# file to the same controllable player rather than waiting for download completion.
elevenlabs_stream_started() {
    wait_audio
    [ -z "$_PREV_TMP_FILE" ] || rm -f "$_PREV_TMP_FILE"
    if $_FIRST; then _THIS_PAUSE=0; else _THIS_PAUSE=$_PAUSE_MS; fi
    _STREAM_RATE="$PLAYBACK_SPEED"
    if $_GENERATED_WITH_V3; then
        _STREAM_RATE=$(/usr/bin/perl -e 'printf "%.6f", $ARGV[0] * $ARGV[1]' "$SPEED" "$PLAYBACK_SPEED")
    fi
    local epoch
    epoch=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\tpcm-stream\n' \
        "$TMP_FILE" "$epoch" "$_OFFSET" "$_SENT_LEN" "$STATUS_FILE" "$_THIS_PAUSE" "$_STREAM_RATE" >&7
    if ! read -r _duration <&8 || ! [[ "$_duration" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        playback_failed
    fi
    _AUDIO_PLAYING=true
    _FIRST=false
    _trace "stream_queued"
}

wait_audio() {
    if [ -n "$_AUDIO_PLAYER_PID" ]; then
        $_AUDIO_PLAYING || return 0
        if ! read -r _done_signal <&8 || [ "$_done_signal" != "DONE" ]; then
            playback_failed
        fi
        _AUDIO_PLAYING=false
    elif [ -n "$PLAY_PID" ]; then
        wait "$PLAY_PID" 2>/dev/null || playback_failed
        PLAY_PID=""
    fi
}

# ── WAV duration from file size (no afinfo/bc fork) ──────────────
# Kokoro outputs 24kHz mono 16-bit WAV: bytes_per_sec = 48000.
wav_duration() {
    local bytes
    bytes=$(stat -f%z "$1" 2>/dev/null) || return 1
    local ms=$(( (bytes - 44) * 1000 / 48000 ))
    printf '%d.%03d' "$((ms / 1000))" "$((ms % 1000))"
}

# ── Generate and play audio (sentence by sentence) ───────────────
# Split text into sentences so:
#   - Local: first sentence plays quickly (avoids long phonemization)
#   - Cloud: only played sentences are billed (cancel saves credits)
_SENTENCES=$(split_sentences "$TEXT")

# Cache epoch once so play_audio doesn't fork perl on every sentence.
# play_audio uses: _BASE_EPOCH + (SECONDS - _BASE_SECONDS)
_BASE_EPOCH=$(/usr/bin/perl -MTime::HiRes=time -e 'printf "%.3f", time')
_BASE_SECONDS=$SECONDS

# Start persistent audio queue player (eliminates ~1s afplay overhead per sentence).
# Falls back to afplay if just-aloud-audio is unavailable or JUST_ALOUD_NO_QUEUE_PLAYER is set.
if [ -x "$_AUDIO_TOOL" ] && [ -z "$JUST_ALOUD_NO_QUEUE_PLAYER" ]; then
    _AUDIO_IN="${TMPDIR:-/tmp}/just_aloud_ain_$$"
    _AUDIO_OUT="${TMPDIR:-/tmp}/just_aloud_aout_$$"
    mkfifo "$_AUDIO_IN" "$_AUDIO_OUT"
    "$_AUDIO_TOOL" play-queue < "$_AUDIO_IN" > "$_AUDIO_OUT" &
    _AUDIO_PLAYER_PID=$!
    exec 7>"$_AUDIO_IN"   # write file paths here
    exec 8<"$_AUDIO_OUT"  # read duration + DONE here
    rm -f "$_AUDIO_IN" "$_AUDIO_OUT"  # safe: open FDs keep pipes alive after unlink
fi

# Negotiate capability so older/standalone players retain the buffered path.
if [ -n "$_AUDIO_PLAYER_PID" ] && [ "${JUST_ALOUD_DISABLE_STREAMING:-0}" != "1" ] &&
   [ "$("$_AUDIO_TOOL" supports-pcm-stream 2>/dev/null)" = "pcm-stream-v1" ]; then
    _STREAM_SESSION_DIR=$(mktemp -d "${TMPDIR:-/tmp/}just-aloud-stream.XXXXXXXXXX") || playback_failed
    chmod 700 "$_STREAM_SESSION_DIR"
    JUST_ALOUD_STREAM_DIR="$_STREAM_SESSION_DIR"
    JUST_ALOUD_PCM_STREAM=1
    _USE_PCM_STREAM=true
fi

# The configured milliseconds represent real elapsed silence. Do not scale them
# by speech speed: a 1000 ms selection must remain one second at every speed.
_PAUSE_MS=$SENTENCE_PAUSE

play_on_device() {
    local engine="$1"
    local playback_rate="$PLAYBACK_SPEED"
    local generator=run_local_tts
    if [ "$engine" = "custom" ]; then
        playback_rate="$CUSTOM_SPEED"
        generator=run_custom_tts
        if ! resolve_custom_provider; then
            osascript -e 'display dialog "The selected custom provider is unavailable. Check its synthesize executable in Just Aloud Settings." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            return 1
        fi
    elif [ "$engine" = "macos" ]; then
        playback_rate="$MACOS_SPEED"
        generator=run_macos_tts
        if ! resolve_macos_voice; then
            osascript -e 'display dialog "No installed macOS voice matches the selected speech language. Choose another voice or language in Just Aloud Settings." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            return 1
        fi
    elif [ "$SPEECH_LANGUAGE" = "de" ]; then
        osascript -e 'display dialog "The Kokoro voices in Just Aloud support English. Choose macOS Speech or ElevenLabs for German." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
        return 1
    fi
    local original_text="$TEXT"
    local first=true
    local pause=0
    _RECORDING_GENERATION_OK=true
    _GENERATED_WITH_V3=false
    while IFS=$'\t' read -r _OFFSET _SENT_LEN _ENCODED_SENTENCE; do
        decode_sentence "$_ENCODED_SENTENCE" || sentence_decode_failed
        [ -n "$_SENTENCE" ] || continue
        TEXT="$_SENTENCE"
        _trace "gen_start"
        if ! "$generator"; then
            _RECORDING_GENERATION_OK=false
            wait_audio
            TEXT="$original_text"
            if [ "$engine" = "macos" ]; then
                osascript -e 'display dialog "macOS Speech stopped before all text could be read. Choose an installed voice in Just Aloud Settings and try again." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            elif [ "$engine" = "custom" ]; then
                osascript -e 'display dialog "The custom provider did not produce playable WAV audio. Check the adapter and try again." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            else
                osascript -e 'display dialog "Kokoro speech generation stopped before all text could be read. Check the local speech setup in Just Aloud Settings." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            fi
            return 1
        fi
        _trace "gen_done"
        _trace "wait_start"
        wait_audio
        _trace "wait_done"
        [ -n "$_PREV_TMP_FILE" ] && rm -f "$_PREV_TMP_FILE"
        [ -n "$_PREV_TMP_DIR" ] && rm -rf "$_PREV_TMP_DIR"
        if $first; then pause=0; else pause=$_PAUSE_MS; fi
        first=false
        _PREV_TMP_FILE="$TMP_FILE"
        _PREV_TMP_DIR="$TMP_DIR"
        _trace "play_start"
        play_audio "$_OFFSET" "$_SENT_LEN" "$pause" "$playback_rate"
        _trace "play_launched"
    done <<< "$_SENTENCES"
    wait_audio
    complete_recording
    TEXT="$original_text"
    return 0
}

if [ "$TTS_BACKEND" = "local" ] || [ "$TTS_BACKEND" = "macos" ] || [ "$TTS_BACKEND" = "custom" ]; then
    play_on_device "$TTS_BACKEND" || exit 1
else
    # ── ElevenLabs (cloud API) ───────────────────────────────────
    # Pipeline: generate next sentence while the current one plays.
    # Download a short opening phrase first instead of buffering a long opening
    # sentence. Resolve transactionally so a filter failure cannot omit text.
    if $_USE_PCM_STREAM; then
        _CLOUD_SENTENCES="$_SENTENCES"
    else
        _CLOUD_SENTENCES=$(printf '%s\n' "$_SENTENCES" | cloud_startup_records) || sentence_decode_failed
    fi
    _FIRST=true
    JUST_ALOUD_PREVIOUS_TEXT=""
    while IFS=$'\t' read -r _OFFSET _SENT_LEN _ENCODED_SENTENCE _CONTINUATION; do
        decode_sentence "$_ENCODED_SENTENCE" || sentence_decode_failed
        [ -z "$_SENTENCE" ] && continue
        _trace "gen_start"
        if ! run_elevenlabs_tts "$_SENTENCE"; then
            _RECORDING_GENERATION_OK=false
            break  # report first- and later-chunk failures below
        fi
        JUST_ALOUD_PREVIOUS_TEXT="$_SENTENCE"
        _trace "gen_done"
        if $_USE_PCM_STREAM; then
            # The player already owns this sentence; only archive its completed
            # audio here. Export never makes a second provider request.
            archive_audio "$_THIS_PAUSE" "$_STREAM_RATE"
            _PREV_TMP_FILE="$TMP_FILE"
            continue
        fi
        _trace "wait_start"
        wait_audio
        _trace "wait_done"
        [ -n "$_PREV_TMP_FILE" ] && rm -f "$_PREV_TMP_FILE"
        if $_FIRST || [ "$_CONTINUATION" = "1" ]; then _THIS_PAUSE=0; else _THIS_PAUSE=$_PAUSE_MS; fi
        _FIRST=false
        _PREV_TMP_FILE="$TMP_FILE"
        _trace "play_start"
        play_audio "$_OFFSET" "$_SENT_LEN" "$_THIS_PAUSE"
        _trace "play_launched"
    done <<< "$_CLOUD_SENTENCES"
    wait_audio
    complete_recording

    if ! $_RECORDING_GENERATION_OK && ! $_FIRST; then
        # Do not replay the whole text via fallback after partial playback.
        # Never mark a partial generation complete or overwrite the last export.
        _FAILURE_DETAIL="Network request failed."
        if [[ "$HTTP_CODE" =~ ^[0-9][0-9][0-9]$ ]] && [ "$HTTP_CODE" != "000" ]; then
            _FAILURE_DETAIL="ElevenLabs returned HTTP ${HTTP_CODE} or empty audio."
        fi
        printf 'Just Aloud: speech stopped before completion. %s\n' "$_FAILURE_DETAIL" >&2
        osascript -e "display dialog \"Speech stopped before all text could be read.\" & return & return & \"${_FAILURE_DETAIL} The incomplete recording was not saved. Please try again.\" with title \"Just Aloud\" buttons {\"OK\"} default button \"OK\" with icon caution"
        exit 1
    fi

    if $_FIRST && ! $_RECORDING_GENERATION_OK; then
        # A transient outage before an audio frame is accepted may use the
        # selected fallback. Never replay text that may already have played.
        _TRANSIENT=false
        if [ "${CURL_EXIT:-0}" -ne 0 ]; then
            _TRANSIENT=true
        else
            case "${HTTP_CODE:-000}" in
                000|200|408|429|5[0-9][0-9]) _TRANSIENT=true ;;
            esac
        fi
        if $_TRANSIENT && [ "$TTS_BACKEND" = "auto" ] && [ "$FALLBACK_ENGINE" != "none" ]; then
            _trace "fallback_$FALLBACK_ENGINE"
            play_on_device "$FALLBACK_ENGINE" || exit 1
        else
            if [ "${HTTP_CODE:-}" = "429" ]; then
                osascript -e 'display dialog "ElevenLabs limited this request. Check your allowance or choose an offline speech engine in Just Aloud Settings." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            elif $_TRANSIENT; then
                osascript -e 'display dialog "ElevenLabs did not return playable audio. Try again or choose an offline speech engine in Just Aloud Settings." with title "Just Aloud" buttons {"OK"} default button "OK" with icon caution'
            else
                SAFE_ERROR=$(head -c 300 "$TMP_FILE" 2>/dev/null | tr -d '\000-\037"\\')
                osascript -e "display dialog \"ElevenLabs API error (HTTP ${HTTP_CODE}):\" & return & return & \"${SAFE_ERROR:-Unknown error}\" with title \"Just Aloud\" buttons {\"OK\"} default button \"OK\" with icon caution"
            fi
            exit 1
        fi
    fi
fi
