#!/usr/bin/env bash
set -euo pipefail

mkdir -p "${HOME}/.local/bin"
ln -s --force --no-dereference "$(realpath aibox.sh)" "${HOME}/.local/bin/aibox"
