#!/usr/bin/env bash
set -euo pipefail

qcow_out=$(
  nix build .#nixosConfigurations.agent.config.system.build.qcow2 \
    --no-link \
    --print-out-paths
)

config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/aibox
mkdir -p "$config_dir"
echo "$qcow_out/nixos.qcow2" >> "$config_dir/qcowpath"
