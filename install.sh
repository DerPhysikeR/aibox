#!/usr/bin/env bash
set -euo pipefail

config_dir="${XDG_CONFIG_HOME:-$HOME/.config}/aibox"

mkdir -p "${config_dir}" "${HOME}/.local/bin"
ln -s --force --no-dereference "$(realpath aibox.sh)" "${HOME}/.local/bin/aibox"
touch "${config_dir}/qcowpath"
