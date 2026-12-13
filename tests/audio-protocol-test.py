"""Regression checks for language detection and terminal queue failures.

Usage: python3 tests/audio-protocol-test.py AUDIO_HELPER
Uses only local fixtures and does not call speech providers.
"""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

helper = str(Path(sys.argv[1]).resolve())

for text, expected in [
    ("Das ist ein deutscher Text. Die Messung beträgt 25 Prozent und dauert 30 Minuten.", "de"),
    ("This is an English text. The measurement is 25 percent and takes 30 minutes.", "en"),
    ("Ce texte est écrit en français et contient plusieurs phrases très claires.", ""),
    ("", ""),
]:
    result = subprocess.run([helper, "detect-language"], input=text,
                            text=True, capture_output=True, check=True, timeout=10)
    assert result.stdout.strip() == expected, (expected, result.stdout)

with tempfile.TemporaryDirectory(prefix="just-aloud-audio-protocol-") as directory:
    root = Path(directory)
    env = {**os.environ, "TMPDIR": directory + "/"}
    empty = root / "empty.wav"
    with wave.open(str(empty), "wb") as audio:
        audio.setparams((1, 2, 44100, 0, "NONE", "not compressed"))
    for record in ["malformed", f"{root / 'missing.wav'}\t0\t0\t4\t{root / 'status'}\t0\t1",
                   f"{empty}\t0\t0\t4\t{root / 'status'}\t0\t1"]:
        result = subprocess.run([helper, "play-queue"], input=record + "\n",
                                text=True, capture_output=True, env=env, timeout=5)
        assert result.returncode == 1, result
        assert result.stdout == "ERROR\n", result.stdout
        assert "DONE" not in result.stdout
        assert directory not in result.stderr, "private path leaked in error"
print("PASS: language detection and explicit playback failures (no false DONE or hanging caller)")
