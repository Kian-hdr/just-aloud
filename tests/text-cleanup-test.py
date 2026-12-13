"""Text-preservation regressions using only the Python standard library."""
import os
from pathlib import Path
import subprocess
import sys

normalizer = Path(__file__).resolve().parent.parent / 'normalize.py'
def clean(text, language='en'):
    return subprocess.run([sys.executable, '-S', str(normalizer)], input=text,
        text=True, capture_output=True, check=True,
        env={**os.environ, 'JUST_ALOUD_LANGUAGE': language}).stdout

assert clean('We have 4 that work. Keep 12 and 25.') == 'We have 4 that work. Keep 12 and 25.'
assert clean('**Keep 4 that work.**') == 'Keep 4 that work.'
assert clean('## Heading\n\nPreserve this sentence.') == 'Section: Heading.\n\nPreserve this sentence.'
text = '**Das kostet 12,50 € und spart 25 %.**\n\nDie Temperatur beträgt 20 °C.'
assert clean(text, 'de') == text.replace('**', '')
table = clean('| Item | Detail |\n| --- | --- |\n| Alpha | Keep every word. |\n| Beta | Keep this sentence too. |')
for phrase in ['Item', 'Detail', 'Alpha', 'Keep every word.', 'Beta', 'Keep this sentence too.']:
    assert phrase in table, (phrase, table)
assert 'Table omitted' not in table
assert clean('[The entire sentence](https://example.com).') == 'The entire sentence.'
assert 'very important' in clean('This is *very important*.')
print('PASS: standalone Markdown cleanup, complete table text, ordinary numbers and German symbols')
