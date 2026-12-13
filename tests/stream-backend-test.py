"""Exercise real interactive streaming with delayed offline curl and silent PCM."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
import wave

root_repo = Path(__file__).resolve().parent.parent
helper = Path(sys.argv[1]).resolve()
checks = 0

def check(value, label):
    global checks
    assert value, label
    checks += 1

with tempfile.TemporaryDirectory(prefix='just-aloud-stream-integration-') as directory:
    root = Path(directory)
    binary = root / 'bin'
    binary.mkdir()
    runtime = root / 'runtime'
    runtime.mkdir()
    recordings = root / 'recordings'
    for source, target in [('just-aloud.sh', 'just-aloud'), ('speech-backend.sh', 'speech-backend.sh')]:
        shutil.copy(root_repo / source, binary / target)
    shutil.copy(helper, binary / 'just-aloud-audio')
    (binary / 'curl').write_text('#!' + sys.executable + r'''
import json, os, pathlib, sys, time
args=sys.argv[1:]
payload=json.loads(args[args.index('-d')+1])
with open(os.environ['TEST_REQUEST_LOG'], 'a') as log: log.write(json.dumps(payload)+'\n')
mode=os.environ.get('TEST_STREAM_MODE', 'ok')
raw=pathlib.Path(args[args.index('-o')+1])
headers=pathlib.Path(args[args.index('-D')+1])
assert '--no-buffer' in args and '--suppress-connect-headers' in args
assert any('output_format=pcm_24000' in a for a in args)
if mode == 'disconnected':
    print('000', end=''); sys.exit(6)
if mode == 'header-stall':
    headers.write_bytes(b'HTTP/2 200\r\nContent-Type: audio/pcm\r\n\r\n')
    print('200', end=''); sys.exit(28)
if mode == 'no-first-byte':
    headers.write_bytes(b'HTTP/2 200\r\nContent-Type: audio/pcm\r\n\r\n')
    time.sleep(12)
    print('200', end=''); sys.exit(28)
if mode == 'service':
    headers.write_bytes(b'HTTP/2 503\r\nContent-Type: application/json\r\n\r\n')
    print('503', end=''); sys.exit(0)
if mode == 'bad-http':
    headers.write_bytes(b'HTTP/2 401\r\nContent-Type: application/json\r\n\r\n')
    raw.write_bytes(b'{"error":"unauthorized"}')
    print('401', end=''); sys.exit(0)
if mode == 'bad-type':
    headers.write_bytes(b'HTTP/2 200\r\nContent-Type: application/json\r\n\r\n')
    raw.write_bytes(b'{"error":"invalid"}')
    print('200', end=''); sys.exit(0)
headers.write_bytes(b'HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200\r\nContent-Type: audio/pcm\r\n\r\n')
with raw.open('wb', buffering=0) as out:
    # Deliver an odd byte boundary, then enough PCM for the350ms reserve
    # at1.2x while retaining the same total sentence duration.
    out.write(b'\0'); time.sleep(.04); out.write(b'\0' * 23999)
    time.sleep(.65)
    if mode == 'network':
        print('MOCK_NETWORK_END', file=sys.stderr, flush=True)
        print('200', end=''); sys.exit(28)
    out.write(b'\0' * (4801 if mode == 'odd' else 4800))
print('MOCK_TRANSFER_END', file=sys.stderr, flush=True)
print('200', end='')
''')
    (binary / 'say').write_text('#!' + sys.executable + r"""
import json, os, pathlib, sys, wave
args = sys.argv[1:]
if args == ['-v', '?']:
    print('Samantha    en_US    # English')
    print('Anna (German (Germany))    de_DE    # Deutsch')
    sys.exit(0)
text = sys.stdin.read()
voice = args[args.index('-v') + 1] if '-v' in args else ''
with pathlib.Path(os.environ['TEST_SAY_LOG']).open('a') as log:
    log.write(json.dumps({'voice': voice, 'text': text.strip()}) + '\n')
assert args[-2:] == ['-f', '-'] and '--file-format=WAVE' in args
with wave.open(args[args.index('-o') + 1], 'wb') as out:
    out.setparams((1, 2, 24000, 0, 'NONE', 'not compressed'))
    out.writeframes(b'\0\0' * 4800)
""")
    (binary / 'osascript').write_text('#!/bin/bash\nexit 0\n')
    for path in binary.iterdir(): path.chmod(0o755)
    requests = root / 'requests.jsonl'
    say_log = root / 'say.jsonl'
    env = {**os.environ, 'HOME': str(root), 'TMPDIR': str(runtime)+'/',
           'PATH': str(binary)+':/usr/bin:/bin', 'VENV_PYTHON': '/missing/python',
           'ELEVENLABS_API_KEY': 'offline-placeholder', 'ELEVENLABS_VOICE_ID': 'unchanged-voice',
           'ELEVENLABS_MODEL_ID': 'eleven_flash_v2_5', 'TTS_BACKEND': 'elevenlabs',
           'TTS_BACKENDS_INSTALLED': 'elevenlabs', 'JUST_ALOUD_MUTE_CHECKED': '1',
           'JUST_ALOUD_DISABLE_STREAMING': '0', 'JUST_ALOUD_NO_QUEUE_PLAYER': '',
           'JUST_ALOUD_DISABLE_RECORDING': '0', 'JUST_ALOUD_RECORDING_ROOT': str(recordings),
           'JUST_ALOUD_STREAM_TRACE': '1', 'TEST_REQUEST_LOG': str(requests),
           'JUST_ALOUD_SAY_BIN': str(binary/'say'), 'TEST_SAY_LOG': str(say_log),
           'SENTENCE_PAUSE': '250', 'SPEED': '1', 'PLAYBACK_SPEED': '1.2',
           'FALLBACK_ENGINE': 'macos', 'MACOS_SPEED': '2.75', 'MACOS_VOICE': '', 'SPEECH_LANGUAGE': 'auto'}
    first = 'A long first sentence with enough detail to exceed the old opening phrase threshold ' * 3 + '.'
    text = first + ' Second sentence.'
    requests.write_text('')
    result = subprocess.run(['/bin/bash', str(binary / 'just-aloud')], input=text,
                            text=True, capture_output=True, env=env, timeout=20)
    check(result.returncode == 0, result.stderr)
    events = result.stderr
    check('terminal=pending' in events, 'audio was scheduled before terminal completion')
    check(events.index('STREAM schedule') < events.index('MOCK_TRANSFER_END'),
          'first audio scheduled before first request finished')
    payloads = [json.loads(line) for line in requests.read_text().splitlines()]
    check(len(payloads) == 2 and payloads[0]['text'] == first+' ', 'streaming bypasses artificial opening split')
    check(''.join(p['text'] for p in payloads) == text, 'stream preserves all selected wording')
    check(all(p['model_id'] == 'eleven_flash_v2_5' and p['voice_settings']['speed'] == 1 for p in payloads),
          'selected model and voice delivery settings retained')
    complete = list(recordings.glob('recording.*/complete'))
    check(len(complete) == 1, 'successful stream has complete recording')
    manifest = (complete[0].parent/'manifest.tsv').read_text().splitlines()
    check(len(manifest) == 2 and [line.split('\t')[2] for line in manifest] == ['1.2', '1.2'],
          'export retains playback speed for both sentences')
    check((complete[0].parent/'pause-2.txt').read_text() == '250', 'configured sentence pause retained')
    check(all((complete[0].parent/line.split('\t')[0]).read_bytes()[:4] == b'RIFF' for line in manifest),
          'stream spool archived as WAV')
    output = root/'export.wav'
    subprocess.run([str(helper), 'export-recording', str(complete[0].parent), str(output)],
                   capture_output=True, check=True, timeout=10)
    with wave.open(str(output)) as audio:
        duration = audio.getnframes()/audio.getframerate()
    check(abs(duration-1.25) < .015, 'stream export preserves both full sentences, speed, and pause')
    check(len(requests.read_text().splitlines()) == 2, 'export never regenerates cloud speech')
    for mode in ['bad-http', 'bad-type', 'odd', 'network', 'disconnected']:
        requests.write_text('')
        result = subprocess.run(['/bin/bash', str(binary / 'just-aloud')], input='Read this sentence.',
                                text=True, capture_output=True, env={**env, 'TEST_STREAM_MODE': mode}, timeout=15)
        check(result.returncode != 0, mode+': failed stream cannot claim success')
        check(list(recordings.glob('recording.*/complete')) == complete, mode+': prior complete export preserved')
        check(not list(runtime.glob('just-aloud-stream.*')), mode+': private spool cleaned')
        if mode in ['bad-http', 'bad-type', 'disconnected']:
            check('stream_queued' not in result.stderr, mode+': rejected response never enters the audio queue')

    def attempt(name, **overrides):
        requests.write_text('')
        say_log.write_text('')
        destination = root / ('capture-' + name)
        result = subprocess.run(['/bin/bash', str(binary/'just-aloud')], input='First sentence. Second sentence.',
                                text=True, capture_output=True, timeout=15,
                                env={**env, 'JUST_ALOUD_RECORDING_ROOT': str(destination), **overrides})
        speech = [json.loads(line) for line in say_log.read_text().splitlines()]
        cloud = [json.loads(line) for line in requests.read_text().splitlines()]
        return result, speech, cloud, destination

    for mode in ['disconnected', 'header-stall', 'service']:
        result, speech, cloud, destination = attempt(
            mode, TTS_BACKEND='auto', TEST_STREAM_MODE=mode, SPEECH_LANGUAGE='de', SENTENCE_PAUSE='10')
        check(result.returncode == 0, mode+': Automatic finishes with built-in speech: '+result.stderr)
        check(len(cloud) == 1 and cloud[0].get('language_code') == 'de',
              mode+': cloud request applies the selected language')
        check(len(speech) == 2 and all(row['voice'] == 'Anna (German (Germany))' for row in speech),
              mode+': fallback uses the installed language voice')
        check(' '.join(row['text'] for row in speech) == 'First sentence. Second sentence.',
              mode+': fallback reads the original text once')
        check('stream_queued' not in result.stderr, mode+': unavailable cloud source never reaches playback')
        complete_native = list(destination.glob('recording.*/complete'))
        check(len(complete_native) == 1, mode+': offline playback produces a complete export')
        native_folder = complete_native[0].parent
        rows = [row.split('\t') for row in (native_folder/'manifest.tsv').read_text().splitlines()]
        check([(row[1], row[2]) for row in rows] == [('0', '2.75'), ('10', '2.75')],
              mode+': native recording keeps fast playback and configured silence')
        native_wav = root / ('export-' + mode + '.wav')
        subprocess.run([str(helper), 'export-recording', str(native_folder), str(native_wav)], check=True)
        with wave.open(str(native_wav)) as audio:
            duration = audio.getnframes()/audio.getframerate()
        check(abs(duration - (.4 / 2.75 + .01)) < .015, mode+': native WAV exports the recorded rate and pause')

    result, speech, cloud, _ = attempt('unconfigured', TTS_BACKEND='auto', ELEVENLABS_API_KEY='')
    check(result.returncode == 0 and len(speech) == 2 and not cloud,
          'fresh Automatic starts on-device without a cloud key')
    started = time.monotonic()
    result, speech, cloud, _ = attempt('first-byte-deadline', TTS_BACKEND='auto',
                                        TEST_STREAM_MODE='no-first-byte', JUST_ALOUD_STARTUP_TIMEOUT='1')
    check(result.returncode == 0 and len(speech) == 2 and len(cloud) == 1 and time.monotonic()-started < 8,
          'first-audio deadline switches to native playback before the mock cloud request ends')
    result, speech, cloud, _ = attempt('macos', TTS_BACKEND='macos', MACOS_VOICE='Selected system voice')
    check(result.returncode == 0 and len(speech) == 2 and not cloud and
          all(row['voice'] == 'Selected system voice' for row in speech),
          'explicit macOS speech uses the chosen local voice and does not request cloud audio')
    result, speech, cloud, _ = attempt('partial', TTS_BACKEND='auto', TEST_STREAM_MODE='network')
    check(result.returncode != 0 and not speech and len(cloud) == 1,
          'Automatic does not replay text after a partial cloud stream')
    result, speech, cloud, _ = attempt('no-fallback', TTS_BACKEND='auto', TEST_STREAM_MODE='service',
                                        FALLBACK_ENGINE='none')
    check(result.returncode != 0 and not speech and len(cloud) == 1, 'no fallback remains cloud-only')
    result, speech, cloud, _ = attempt('explicit-cloud', TTS_BACKEND='elevenlabs', TEST_STREAM_MODE='service')
    check(result.returncode != 0 and not speech and len(cloud) == 1, 'explicit ElevenLabs remains cloud-only')

print(f'PASS: {checks} offline backend/stream/export integration checks')
