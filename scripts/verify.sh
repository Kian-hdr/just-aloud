#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
bash -n just-aloud.sh speech-backend.sh headless-generate.sh install-local.sh install.command uninstall.command release.sh scripts/*.sh
python3 -m py_compile normalize.py tts_server.py agent/server.py
python3 agent/test_server.py
python3 agent/test_install.py
./tests/enhanced-test.sh
./tests/distribution-test.sh
bash tests/test.sh --fast
bash tests/sentence-pause-slider-test.sh
bash tests/menu-layout-test.sh
bash tests/media-controls-test.sh
bash tests/credit-usage-test.sh
bash tests/recording-test.sh
./scripts/scan-secrets.sh
./scripts/scan-personal-data.sh
cmp LICENSE <(git show v1.1.0:LICENSE)
git diff --check
printf 'PASS: verification suite\n'
