#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VENV="${GENIEHIVE_VENV:-$ROOT/.venv}"
BASHRC="${BASHRC_PATH:-$HOME/.bashrc}"

command -v uv >/dev/null 2>&1 || {
  echo 'uv is required. Install uv, then rerun this script.' >&2
  exit 1
}

if [[ -e "$VENV" && ! -x "$VENV/bin/python" ]]; then
  echo "Refusing to use existing path without a venv Python: $VENV" >&2
  exit 1
fi

if [[ ! -x "$VENV/bin/python" ]]; then
  uv venv --python 3.12 "$VENV"
fi

# Install GenieHive itself and its declared runtime dependencies into the
# dedicated environment. uv updates the environment on later reruns.
uv pip install --python "$VENV/bin/python" -e "$ROOT"

mkdir -p "$(dirname "$BASHRC")"
touch "$BASHRC"
if ! grep -Fq '# GenieHive / FreeHand local environment' "$BASHRC"; then
  cat >>"$BASHRC" <<EOF

# GenieHive / FreeHand local environment
export GENIEHIVE_VENV="$VENV"
export FREEHAND_VENV="/home/netuser/dev/amonhen/model-evaluations/freehand-venv"
EOF
fi

printf 'Created/updated GenieHive environment: %s\n' "$VENV"
printf 'Added environment exports to: %s\n' "$BASHRC"
printf 'Reload them with: source %q\n' "$BASHRC"
