"""Exercise an explicitly selected custom provider using synthetic silent WAV."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import wave

source_root = Path(__file__).resolve().parent.parent
helper = Path(sys.argv[1]).resolve()
check_count = 0


def check(condition, message):
    global check_count
    assert condition, message
    check_count += 1


with tempfile.TemporaryDirectory(prefix="just-aloud-provider-") as directory:
    root = Path(directory)
    home = root / "home"
    runtime = root / "runtime"
    config = root / "config"
    providers = config / "providers"
    provider = providers / "offline-fixture"
    binary = root / "bin"
    for folder in (home, runtime, provider, binary):
        folder.mkdir(parents=True)

    for filename in ("just-aloud.sh", "speech-backend.sh"):
        shutil.copy(source_root / filename, binary / filename)
    shutil.copy(helper, binary / "just-aloud-audio")

    def executable(path, contents):
        path.write_text(contents)
        path.chmod(0o755)

    for external in ("curl", "security", "say"):
        executable(binary / external, '#!/bin/bash\nprintf "%s\\n" "$0" >> "$CLOUD_LOG"\nexit 90\n')
    executable(binary / "osascript", '#!/bin/bash\nprintf "%s\\n" "$*" >> "$DIALOG_LOG"\n')
    entry = provider / "synthesize"
    executable(entry, "#!" + sys.executable + "\n" + r"""
import json, os, sys, time, wave
from pathlib import Path

flag_output, output, flag_language, language = sys.argv[1:]
assert flag_output == '--output' and flag_language == '--language'
output = Path(output)
assert output.is_absolute() and not output.exists()
assert output.parent == Path(os.environ['TMPDIR'])
assert os.environ['PATH'] == '/usr/bin:/bin'
assert os.environ['LANG'] == 'en_US.UTF-8'
assert 'ELEVENLABS_API_KEY' not in os.environ and 'FIXTURE_SECRET' not in os.environ
assert 'JUST_ALOUD_MANAGED_KEY_FILE' not in os.environ
text = sys.stdin.buffer.read().decode('utf-8')
with Path('invocations.jsonl').open('a') as log:
    log.write(json.dumps({'text': text, 'language': language}) + '\n')
if Path('hold').is_file():
    Path('running').write_text(str(os.getpid()))
    time.sleep(40)
if Path('bad-output').is_file():
    output.write_text('not audio')
elif Path('symbolic-output').is_file():
    output.symlink_to(Path('target.wav').resolve())
else:
    with wave.open(str(output), 'wb') as out:
        out.setparams((1, 2, 24000, 0, 'NONE', 'not compressed'))
        out.writeframes(b'\0\0' * 4800)
""")

    cloud_log = root / "cloud.log"
    dialog_log = root / "dialogs.log"
    settings = config / "config"
    settings.write_text('TTS_BACKEND="custom"\nCUSTOM_PROVIDER_ID="offline-fixture"\n'
                        'CUSTOM_SPEED="2.75"\nSPEECH_LANGUAGE="de"\nSENTENCE_PAUSE="10"\n')
    command = ["/bin/bash", str(binary / "just-aloud.sh")]
    env = {**os.environ, "HOME": str(home), "TMPDIR": str(runtime) + "/",
           "PATH": str(binary) + ":/usr/bin:/bin", "VENV_PYTHON": "/missing/python",
           "JUST_ALOUD_CONFIG_DIR": str(config), "JUST_ALOUD_MUTE_CHECKED": "1",
           "JUST_ALOUD_NO_QUEUE_PLAYER": "", "JUST_ALOUD_DISABLE_RECORDING": "0",
           "CLOUD_LOG": str(cloud_log), "DIALOG_LOG": str(dialog_log),
           "ELEVENLABS_API_KEY": "synthetic-unused", "FIXTURE_SECRET": "synthetic-unused"}

    def attempt(name, text="Hällo Welt. Ein zweiter Satz.", **overrides):
        invocation_log = provider / "invocations.jsonl"
        invocation_log.unlink(missing_ok=True)
        recording_root = root / ("recordings-" + name)
        result = subprocess.run(command, input=text, text=True, capture_output=True, timeout=10,
                                env={**env, "JUST_ALOUD_RECORDING_ROOT": str(recording_root), **overrides})
        invocations = [json.loads(line) for line in invocation_log.read_text().splitlines()] if invocation_log.exists() else []
        recordings = list(recording_root.glob("recording.*/complete"))
        check(not cloud_log.exists(), name + ": no cloud call or Keychain lookup")
        return result, invocations, recordings

    result, invocations, recordings = attempt("valid")
    check(result.returncode == 0, result.stderr)
    check(len(invocations) == 2 and "".join(row["text"] for row in invocations) == "Hällo Welt. Ein zweiter Satz.",
          "the bridge receives exact UTF-8 sentences over stdin")
    check(all(row["language"] == "de" for row in invocations), "selected language reaches every invocation")
    check(len(recordings) == 1, "bundle retains one complete recording")
    recording = recordings[0].parent
    manifest = [line.split("\t") for line in (recording / "manifest.tsv").read_text().splitlines()]
    check([(row[1], row[2]) for row in manifest] == [("0", "2.75"), ("10", "2.75")],
          "custom speech preserves listening speed and the sentence pause")
    exported = root / "export.wav"
    subprocess.run([str(helper), "export-recording", str(recording), str(exported)], check=True)
    with wave.open(str(exported)) as audio:
        duration = audio.getnframes() / audio.getframerate()
    check(abs(duration - (0.4 / 2.75 + 0.01)) < 0.015, "WAV export preserves playback speed and pause")

    result, invocations, _ = attempt("automatic-language", SPEECH_LANGUAGE="auto")
    check(result.returncode == 0 and all(row["language"] == "auto" for row in invocations),
          "the adapter can perform its own automatic language detection")

    for slug in ("../offline-fixture", "Offline-fixture", "a" * 49, "missing"):
        result, invocations, recordings = attempt("slug", CUSTOM_PROVIDER_ID=slug)
        check(result.returncode != 0 and not invocations and not recordings, "unsafe or absent ID must not run")

    provider_alias = providers / "alias"
    provider_alias.symlink_to(provider, target_is_directory=True)
    result, invocations, _ = attempt("provider-symlink", CUSTOM_PROVIDER_ID="alias")
    check(result.returncode != 0 and not invocations, "symbolic provider directory must not run")
    config_alias = root / "alias-config"
    config_alias.symlink_to(config, target_is_directory=True)
    result, invocations, _ = attempt("config-symlink", JUST_ALOUD_CONFIG_DIR=str(config_alias),
                                     TTS_BACKEND="custom", CUSTOM_PROVIDER_ID="offline-fixture")
    check(result.returncode != 0 and not invocations, "symbolic configuration directory must not run")

    moved_entry = provider / "synthesize-real"
    entry.rename(moved_entry)
    entry.symlink_to(moved_entry)
    result, invocations, _ = attempt("entry-symlink")
    check(result.returncode != 0 and not invocations, "symbolic executable must not run")
    entry.unlink()
    moved_entry.rename(entry)

    with wave.open(str(provider / "target.wav"), "wb") as wav:
        wav.setparams((1, 2, 24000, 0, "NONE", "not compressed"))
        wav.writeframes(b"\0\0" * 100)
    for flag in ("bad-output", "symbolic-output"):
        (provider / flag).touch()
        result, invocations, recordings = attempt(flag)
        check(result.returncode != 0 and len(invocations) == 1 and not recordings,
              "invalid adapter output must never be marked complete")
        check("playable WAV" in dialog_log.read_text(), "the app explains a rejected provider output")
        (provider / flag).unlink()

    (provider / "hold").touch()
    process = subprocess.Popen(command, stdin=subprocess.PIPE, text=True,
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    try:
        process.stdin.write("Cancel this synthesis.")
        process.stdin.close()
        running = provider / "running"
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline and not running.exists():
            time.sleep(0.05)
        check(running.exists(), "fixture began synthesis")
        child = int(running.read_text())
        process.terminate()
        check(process.wait(timeout=4) != 0, "cancellation exits promptly")
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            try:
                os.kill(child, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        else:
            raise AssertionError("provider process survived cancellation")
        check(not list(runtime.glob("just_aloud_custom_*")), "cancellation cleans temporary adapter files")
    finally:
        if process.poll() is None:
            process.kill()
            process.wait(timeout=4)

print(f"PASS: {check_count} offline custom-provider checks")
