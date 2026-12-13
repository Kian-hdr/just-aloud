"""Offline growing-PCM playback, controls, failures, and lossless WAV archival.

Usage: python3 tests/stream-player-test.py AUDIO_HELPER
All output samples are silence. No network or speech generation is used.
"""
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import time
import wave

helper = str(Path(sys.argv[1]).resolve())
checks = 0


def check(value, label):
    global checks
    assert value, label
    checks += 1


def wait_until(predicate, label, seconds=4):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if predicate():
            check(True, label)
            return
        time.sleep(.01)
    raise AssertionError(label)


def line(process, seconds=5):
    assert select.select([process.stdout], [], [], seconds)[0], 'no protocol response'
    return process.stdout.readline().strip()


check(subprocess.check_output([helper, 'supports-pcm-stream'], text=True).strip() == 'pcm-stream-v1',
      'stream capability is explicit')
with tempfile.TemporaryDirectory(prefix='just-aloud-stream-') as directory:
    root = Path(directory)
    env = {**os.environ, 'TMPDIR': directory + '/', 'JUST_ALOUD_STREAM_TRACE': '1'}
    state = root / 'just_aloud_audio_state'
    control = root / 'just_aloud_audio_control'

    def launch(name, rate=1, pause=0):
        raw = root / name
        raw.write_bytes(b'')
        trace_path = root / (name + '.trace')
        with trace_path.open('w') as trace:
            process = subprocess.Popen([helper, 'play-queue'], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                       stderr=trace, text=True, env=env)
        process.trace_path = trace_path
        process.stdin.write(f'{raw}\t0\t0\t20\t{root / "status"}\t{pause}\t{rate}\tpcm-stream\n')
        process.stdin.flush()
        check(line(process) == '0.000', 'unknown stream duration acknowledges immediately')
        return process, raw

    def state_is(value):
        return state.exists() and state.read_text().strip() == value

    def command(value):
        temporary = root / 'command.tmp'
        temporary.write_text(value + '\n')
        temporary.replace(control)

    # A network packet is not a safe playback buffer, especially at fast rates.
    process, raw = launch('fragment.pcm', rate=4)
    try:
        raw.write_bytes(b'\0\0' * 480)
        Path(str(raw) + '.ready').write_text('OK\n')
        time.sleep(.18)
        check('STREAM schedule ' not in process.trace_path.read_text(),
              'tiny first packet waits for rate-scaled prebuffer')
        with raw.open('ab') as out:
            out.write(b'\0\0' * 239_520)
        wait_until(lambda: state_is('playing'), 'adequate prebuffer starts before transfer completes')
        trace = process.trace_path.read_text()
        before_start = trace.split('STREAM start ')[0]
        scheduled = sum(int(row.split(' frames=')[1].split()[0])
                        for row in before_start.splitlines() if row.startswith('STREAM schedule '))
        check(scheduled >= 144_000, 'fast playback queues at least1.5 output seconds before starting')
        Path(str(raw) + '.done').write_text('OK\n')
        check(line(process) == 'DONE', 'buffered fast stream drains successfully')
        process.stdin.close()
        check(process.wait(timeout=3) == 0, 'buffered fast stream exits cleanly')
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)

    # Headers accepted and an initial block are sufficient, without final marker.
    process, raw = launch('live.pcm', rate=1.2)
    try:
        raw.write_bytes(b'\0\0' * 48_000)
        time.sleep(.08)
        check(not state_is('playing'), 'unaccepted HTTP body never reaches playback')
        Path(str(raw) + '.ready').write_text('OK\n')
        wait_until(lambda: state_is('playing'), 'plays first samples before response completes')
        check(not Path(str(raw) + '.done').exists(), 'playback begins before transfer terminal marker')
        Path(str(raw) + '.done').write_text('')
        time.sleep(.05)
        check(process.poll() is None, 'empty in-progress terminal marker is pending')
        status = (root / 'status').read_text().splitlines()
        check(status[4] == 'pcm-stream', 'stream status explicitly marks duration as provisional')
        check(abs(float(status[1]) - 2 / 1.2) < .002, 'status accounts for retained playback rate')
        command('pause')
        wait_until(lambda: state_is('paused'), 'pause remains available during transfer')
        with raw.open('ab') as out:
            out.write(b'\0\0' * 24_000)
        command('seek:10')
        wait_until(lambda: 'seek frame=71999' in process.trace_path.read_text(), 'forward seek command consumed')
        check(state_is('paused'), 'forward seek preserves pause while transfer is active')
        command('seek:-10')
        wait_until(lambda: 'seek frame=0' in process.trace_path.read_text(), 'backward seek command consumed')
        check(state_is('paused'), 'backward seek preserves pause while transfer is active')
        Path(str(raw) + '.done').write_text('OK\n')
        check(not select.select([process.stdout], [], [], .05)[0], 'successful transfer does not finish paused audio')
        command('play')
        wait_until(lambda: state_is('playing'), 'resume continues same streamed audio')
        check(line(process, 6) == 'DONE', 'DONE follows actual drain of successful stream')
        process.stdin.close()
        check(process.wait(timeout=3) == 0, 'successful stream exits cleanly')
        trace = process.trace_path.read_text()
        check('terminal=pending' in trace, 'buffers scheduled before transfer completion')
        check('seek frame=71999 received=72000 paused=true' in trace,
              'forward seek clamps to downloaded samples')
        check('seek frame=0 received=72000 paused=true' in trace, 'backward seek clamps at beginning')
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)
        if sys.exc_info()[0] is not None:
            print(process.trace_path.read_text(), file=sys.stderr)

    # A temporary underrun is standby, not completion, and resumes on new bytes.
    process, raw = launch('underrun.pcm')
    try:
        raw.write_bytes(b'\0\0' * 9_600)
        Path(str(raw) + '.ready').write_text('OK\n')
        wait_until(lambda: state_is('playing'), 'underrun fixture starts before EOF')
        wait_until(lambda: state_is('idle'), 'missing network samples report standby')
        check(not select.select([process.stdout], [], [], .05)[0], 'underrun does not report DONE')
        schedules_before = process.trace_path.read_text().count('STREAM schedule ')
        with raw.open('ab') as out:
            out.write(b'\0\0' * 480)
        time.sleep(.1)
        check(process.trace_path.read_text().count('STREAM schedule ') == schedules_before,
              'underrun waits for jitter reserve instead of stuttering on each packet')
        with raw.open('ab') as out:
            out.write(b'\0\0' * 9_120)
        wait_until(lambda: state_is('playing'), 'new PCM resumes after underrun')
        Path(str(raw) + '.done').write_text('OK\n')
        check(line(process) == 'DONE', 'resumed stream finishes only after success')
        process.stdin.close()
        check(process.wait(timeout=3) == 0, 'underrun recovery exits cleanly')
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)

    # A partial packet remaining in the spool must not hide a drained node.
    process, raw = launch('partial-tail.pcm')
    try:
        raw.write_bytes(b'\0\0' * 10_000)
        Path(str(raw) + '.ready').write_text('OK\n')
        wait_until(lambda: state_is('playing'), 'partial-tail fixture starts')
        wait_until(lambda: state_is('idle'), 'partial packet cannot hide a drained playback queue')
        schedules_before = process.trace_path.read_text().count('STREAM schedule ')
        with raw.open('ab') as out:
            out.write(b'\0\0' * 480)
        time.sleep(.1)
        check(process.trace_path.read_text().count('STREAM schedule ') == schedules_before,
              'partial-tail underrun retains jitter reserve')
        command('seek:-10')
        wait_until(lambda: 'seek frame=0' in process.trace_path.read_text(),
                   'backward seeking after underrun restarts from retained samples')
        wait_until(lambda: state_is('playing'), 'seek after underrun plays retained audio')
        Path(str(raw) + '.done').write_text('OK\n')
        check(line(process) == 'DONE', 'terminal success flushes short final packet')
        trace = process.trace_path.read_text()
        check('complete frame=10480' in trace, 'short tail retains every source frame')
        process.stdin.close()
        check(process.wait(timeout=3) == 0, 'partial-tail stream exits cleanly')
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)

    # Pausing in the gap between sentences applies to the next streamed item.
    process, raw = launch('before-gap.pcm', rate=2.75)
    try:
        raw.write_bytes(b'\0\0' * 2_400)
        Path(str(raw) + '.ready').write_text('OK\n')
        Path(str(raw) + '.done').write_text('OK\n')
        check(line(process) == 'DONE', 'first sentence completes')
        command('pause')
        time.sleep(.12)
        raw = root / 'after-gap.pcm'
        raw.write_bytes(b'\0\0' * 2_400)
        Path(str(raw) + '.ready').write_text('OK\n')
        Path(str(raw) + '.done').write_text('OK\n')
        process.stdin.write(f'{raw}\t0\t20\t20\t{root / "status"}\t10\t2.75\tpcm-stream\n')
        process.stdin.flush()
        check(line(process) == '0.000', 'next stream acknowledges while paused')
        wait_until(lambda: state_is('paused'), 'pause between sentences persists into next stream')
        check(not select.select([process.stdout], [], [], .1)[0], 'next paused stream never drains prematurely')
        command('play')
        check(line(process) == 'DONE', 'next sentence resumes with same controls')
        process.stdin.close()
        check(process.wait(timeout=3) == 0, 'multi-sentence stream exits cleanly')
        trace = process.trace_path.read_text()
        check(trace.count('STREAM graph configured') == 1,
              '2.75× sentences with a 10 ms pause reuse the output engine')
        check(trace.count('rate=2.75') == 2, 'both sentences retain fast playback')
    finally:
        if process.poll() is None:
            process.terminate()
            process.wait(timeout=3)

    for name, samples, ready, terminal in [
        ('failed.pcm', b'\0\0' * 480, True, 'ERROR'),
        ('unaccepted.pcm', b'{"error":"unauthorized"}', False, 'OK'),
        ('truncated.pcm', b'\0\0\1', True, 'OK'),
        ('empty.pcm', b'', True, 'OK'),
    ]:
        process, raw = launch(name)
        raw.write_bytes(samples)
        if ready:
            Path(str(raw) + '.ready').write_text('OK\n')
        Path(str(raw) + '.done').write_text(terminal + '\n')
        check(line(process) == 'ERROR', 'failed/truncated/unaccepted/empty streams fail explicitly')
        check(process.wait(timeout=3) == 1, 'stream failure exits unsuccessfully')
        check('DONE' not in process.stdout.read(), 'failed stream never claims completion')

    raw = root / 'export.pcm'
    samples = bytes([0, 0, 255, 127, 0, 128, 255, 255]) * 100
    raw.write_bytes(samples)
    destination = root / 'export.wav'
    subprocess.run([helper, 'pcm-to-wav', str(raw), str(destination)], check=True)
    with wave.open(str(destination), 'rb') as wav:
        check(wav.getnchannels() == 1 and wav.getsampwidth() == 2 and wav.getframerate() == 24000,
              'WAV retains requested mono16bit24kHz format')
        check(wav.readframes(wav.getnframes()) == samples, 'WAV archival retains every original PCM byte')
    before = destination.read_bytes()
    check(subprocess.run([helper, 'pcm-to-wav', str(raw), str(destination)], capture_output=True).returncode == 1,
          'WAV conversion refuses overwrite')
    check(destination.read_bytes() == before, 'existing WAV remains intact')
    raw.write_bytes(b'\0')
    check(subprocess.run([helper, 'pcm-to-wav', str(raw), str(root / 'bad.wav')], capture_output=True).returncode == 1,
          'truncated PCM cannot become a complete WAV')

print(f'PASS: {checks} offline streaming player checks (silence only; no provider requests)')
