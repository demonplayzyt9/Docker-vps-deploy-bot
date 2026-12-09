#!/usr/bin/env bash
set -Eeuo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT"
command -v python3 >/dev/null || { echo 'Python 3 missing'; exit 1; }
python3 -m py_compile "$ROOT/bot.py" "$ROOT/docker_node_agent.py"
bash -n "$ROOT/install.sh"
python3 -m unittest discover -s "$ROOT/tests" -v
python3 - <<'PY' "$ROOT/requirements.txt"
import sys
from pathlib import Path
p=Path(sys.argv[1])
lines=[x.strip() for x in p.read_text().splitlines() if x.strip() and not x.lstrip().startswith('#')]
if not lines: raise SystemExit('requirements.txt is empty')
print('Declared Python dependencies:', ', '.join(lines))
PY
for f in bot.py docker_node_agent.py install.sh requirements.txt README.md; do [[ -s "$ROOT/$f" ]] || { echo "Missing/empty release file: $f"; exit 1; }; done
if command -v docker >/dev/null 2>&1; then
  docker info >/dev/null 2>&1 && echo 'Docker daemon: available' || echo 'Docker daemon: unavailable'
  docker info --format 'Storage driver: {{.Driver}}' 2>/dev/null || true
else
  echo 'Docker CLI: not installed (install.sh can install it)'
fi
printf '\nSyntax and package-file checks passed. Host capability checks are informational.\n'
