"""Offline fast-start coverage: lossless records and the real cloud/queue pipeline."""
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / 'just-aloud.sh'
source = SOURCE.read_text()
functions = source[source.index('cloud_startup_records() {'):source.index('decode_sentence() {')]
checks = 0


def check(value, description):
    global checks
    assert value, description
    checks += 1


def record(text, offset=0):
    return f'{offset}\t{len(text)}\t{base64.b64encode(text.encode()).decode()}'


def transform(first, offset=0, later='Later sentence.'):
    result = subprocess.run(['/bin/bash', '-c', functions + '\ncloud_startup_records'],
                            input=record(first, offset) + '\n' + record(later, offset+len(first)) + '\n',
                            text=True, capture_output=True, check=True)
    return [row.split('\t') for row in result.stdout.splitlines()]


cases = [
    'A brief opening sentence.',
    'x' * 400,
    '日本語' * 100,
    ('A natural opening clause with enough useful context to sound complete, ' * 2) + 'more detail ' * 25,
    ('Café 👩🏽‍🚀 日本語 naïve\tand a line\n\n' * 10),
    'word ' * 75,
]
for index, text in enumerate(cases):
    rows = transform(text, 7)
    opening = rows[:-1]
    decoded = [base64.b64decode(row[2], validate=True).decode() for row in opening]
    check(''.join(decoded) == text, f'case {index}: exact text preservation')
    cursor = 7
    for row, chunk in zip(opening, decoded):
        check(int(row[0]) == cursor and int(row[1]) == len(chunk), f'case {index}: Unicode offsets')
        cursor += len(chunk)
    check(rows[-1] == record('Later sentence.', 7+len(text)).split('\t'), 'later sentence untouched')
    if index < 3:
        check(len(opening) == 1, 'short opening and unbreakable text untouched')
    else:
        check(len(opening) == 2 and 60 <= len(decoded[0]) <= 140, 'long opening has short natural prefix')
        check(len(opening[0]) == 3 and opening[1][3] == '1', 'only artificial join marked continuation')
        check(decoded[0][-1].isspace() and not decoded[1][0].isspace(), 'split at full whitespace boundary')

with tempfile.TemporaryDirectory(prefix='just-aloud-startup-') as temp:
    root = Path(temp)
    bin_dir = root / 'bin'
    runtime = root / 'runtime'
    bin_dir.mkdir()
    runtime.mkdir()
    shutil.copy(SOURCE, bin_dir / 'just-aloud')
    shutil.copy(ROOT / 'speech-backend.sh', bin_dir / 'speech-backend.sh')
    (bin_dir / 'just-aloud-audio').write_text('''#!/bin/bash
case "$1" in
  detect-language) printf 'en\\n';;
  play-queue)
    while IFS= read -r row; do
      printf '%s\\n' "$row" >> "$TEST_QUEUE_LOG"
      printf '0.1\\nDONE\\n'
    done;;
esac
''')
    (bin_dir / 'curl').write_text('#!' + sys.executable + '''
import json, os, pathlib, sys
args=sys.argv[1:]
payload=json.loads(args[args.index('-d')+1])
with open(os.environ['TEST_REQUEST_LOG'], 'a') as out: out.write(json.dumps(payload)+'\\n')
pathlib.Path(args[args.index('-o')+1]).write_bytes(b'offline-audio-fixture')
print('200', end='')
''')
    (bin_dir / 'osascript').write_text('#!/bin/bash\nexit 90\n')
    for path in bin_dir.iterdir():
        path.chmod(0o755)
    requests = root / 'requests.jsonl'
    queue = root / 'queue.tsv'
    first = 'A natural opening phrase with enough context for the listener, ' * 5
    text = first + '. Later sentence.'
    env = {**os.environ, 'HOME': str(root), 'TMPDIR': str(runtime)+'/',
           'PATH': str(bin_dir)+':/usr/bin:/bin', 'VENV_PYTHON': '/missing/python',
           'ELEVENLABS_API_KEY': 'offline-placeholder', 'ELEVENLABS_VOICE_ID': 'offline-voice',
           'ELEVENLABS_MODEL_ID': 'eleven_flash_v2_5', 'TTS_BACKEND': 'elevenlabs',
           'TTS_BACKENDS_INSTALLED': 'elevenlabs', 'JUST_ALOUD_MUTE_CHECKED': '1',
           'JUST_ALOUD_DISABLE_RECORDING': '1', 'JUST_ALOUD_NO_QUEUE_PLAYER': '',
           'TEST_REQUEST_LOG': str(requests), 'TEST_QUEUE_LOG': str(queue),
           'SENTENCE_PAUSE': '250', 'SPEED': '1', 'PLAYBACK_SPEED': '1.2'}
    result = subprocess.run(['/bin/bash', str(bin_dir / 'just-aloud')], input=text,
                            text=True, capture_output=True, env=env, timeout=30)
    check(result.returncode == 0, result.stderr)
    payloads = [json.loads(line) for line in requests.read_text().splitlines()]
    queued = [row.split('\t') for row in queue.read_text().splitlines()]
    check(len(payloads) == len(queued) == 3, 'prefix, continuation, and next sentence each queued once')
    check(''.join(p['text'] for p in payloads) == text, 'actual cloud requests preserve exact text')
    check(len(payloads[0]['text']) <= 140, 'actual first cloud request bounded')
    check([row[5] for row in queued] == ['0', '0', '250'], 'no configured pause at artificial join')
    check(all(row[6] == '1.2' for row in queued), 'playback speed preserved')
    check(payloads[1]['previous_text'] == payloads[0]['text'], 'continuation receives prefix context')
    check(payloads[2]['previous_text'] == payloads[1]['text'], 'next sentence receives preceding context')
    cursor = 0
    for payload, row in zip(payloads, queued):
        offset, length = int(row[2]), int(row[3])
        check(offset == cursor and text[offset:offset+length] == payload['text'], 'actual queued offsets exact')
        cursor = offset + length

print(f'PASS: {checks} offline startup-latency checks; no network or audible synthesis')
