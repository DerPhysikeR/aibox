#!/usr/bin/env bash
# Keep existing installations (symlinks to aibox.sh) working.
set -eu
exec python3 -I "$(dirname "$(realpath "${BASH_SOURCE[0]}")")/aibox.py" "$@"
