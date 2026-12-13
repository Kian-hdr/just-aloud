"""Exercise real interactive streaming with delayed offline curl and silent PCM."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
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
    (binary / 'osascript').write_text('#!/bin/bash\nexit 0\n')
    for path in binary.iterdir(): path.chmod(0o755)
    requests = root / 'requests.jsonl'
    env = {**os.environ, 'HOME': str(root), 'TMPDIR': str(runtime)+'/',
           'PATH': str(binary)+':/usr/bin:/bin', 'VENV_PYTHON': '/missing/python',
           'ELEVENLABS_API_KEY': 'offline-placeholder', 'ELEVENLABS_VOICE_ID': 'unchanged-voice',
           'ELEVENLABS_MODEL_ID': 'eleven_flash_v2_5', 'TTS_BACKEND': 'elevenlabs',
           'TTS_BACKENDS_INSTALLED': 'elevenlabs', 'JUST_ALOUD_MUTE_CHECKED': '1',
           'JUST_ALOUD_DISABLE_STREAMING': '0', 'JUST_ALOUD_NO_QUEUE_PLAYER': '',
           'JUST_ALOUD_DISABLE_RECORDING': '0', 'JUST_ALOUD_RECORDING_ROOT': str(recordings),
           'JUST_ALOUD_STREAM_TRACE': '1', 'TEST_REQUEST_LOG': str(requests),
           'SENTENCE_PAUSE': '250', 'SPEED': '1', 'PLAYBACK_SPEED': '1.2'}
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
    for mode in ['bad-http', 'bad-type', 'odd', 'network']:
        requests.write_text('')
        result = subprocess.run(['/bin/bash', str(binary / 'just-aloud')], input='Read this sentence.',
                                text=True, capture_output=True, env={**env, 'TEST_STREAM_MODE': mode}, timeout=15)
        check(result.returncode != 0, mode+': failed stream cannot claim success')
        check(list(recordings.glob('recording.*/complete')) == complete, mode+': prior complete export preserved')
        check(not list(runtime.glob('just-aloud-stream.*')), mode+': private spool cleaned')
        if mode in ['bad-http', 'bad-type']:
            check('STREAM schedule' not in result.stderr, mode+': HTTP/JSON body never played as audio')

print(f'PASS: {checks} offline backend/stream/export integration checks')
