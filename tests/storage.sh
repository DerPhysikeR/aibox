#!/usr/bin/env bash
# Workspace and QEMU argument regression tests. No VM or Nix build needed.
set -euo pipefail
launcher=$(realpath "$(dirname "$0")/../aibox.sh")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export XDG_CONFIG_HOME=$tmp/config PATH=$tmp/bin:$PATH
config=$XDG_CONFIG_HOME/aibox
mkdir -p "$tmp/bin" "$config/mitmproxy" "$config/workspace-image"
printf test > "$config/mitmproxy/mitmproxy-ca.pem"
touch "$config/workspace-image/nixos.qcow2"
printf '#!/bin/sh\nexit 0\n' > "$tmp/bin/nix-store"
printf '#!/bin/sh\nexec sleep 2\n' > "$tmp/bin/mitmdump"
printf '#!/bin/sh\ntest -f .aibox/mitmdump.pid\n' > "$tmp/bin/nc"
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > args\n' > "$tmp/bin/qemu-system-x86_64"
chmod +x "$tmp/bin/"*

cd "$tmp"
git init -q workspace-test
cd workspace-test
"$launcher" init
[[ -d .aibox/workspace && ! -e .aibox/aibox.qcow2 ]]
echo original > .aibox/workspace/keep
ports=$(cksum .aibox/*_port)
"$launcher" init
[[ $(cksum .aibox/*_port) == "$ports" && $(<.aibox/workspace/keep) == original ]]
printf '{}\n' > .aibox/credentials.json
"$launcher" up
grep -Fxq "file=$config/workspace-image/nixos.qcow2,format=qcow2,if=virtio,snapshot=on" .aibox/args
grep -Fxq 'type=1,product=aibox-workspace' .aibox/args
grep -Fq "path=$PWD/.aibox/workspace," .aibox/args
rm -rf .aibox/workspace .aibox/mitmdump.pid
if "$launcher" up; then exit 1; fi # never silently use a disposable home

if "$launcher" init; then exit 1; fi # don't recreate a missing home for an existing box
ln -s "$tmp" .aibox/workspace
if "$launcher" up; then exit 1; fi # don't export a symlink target
