#!/usr/bin/env sh
set -eu

script_dir=$(CDPATH='' cd "$(dirname "$0")" && pwd)
cd "$script_dir/.."

python3 -B scripts/security_boundaries.py
python3 -B scripts/security_inventory.py --check
