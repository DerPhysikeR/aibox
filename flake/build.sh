#!/usr/bin/env bash
set -euo pipefail

config_dir=${XDG_CONFIG_HOME:-$HOME/.config}/aibox
mkdir -p "$config_dir"
nix build .#nixosConfigurations.agent.config.system.build.qcow2 \
  --out-link "$config_dir/workspace-image"
