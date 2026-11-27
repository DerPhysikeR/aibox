#!/usr/bin/env bash
# Launcher storage-mode/argument regression tests. No VM or Nix build needed.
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
ports=$(cksum .aibox/*_port)
"$launcher" init
[[ $(cksum .aibox/*_port) == "$ports" ]]
"$launcher" up
grep -Fq 'snapshot=on' .aibox/args
grep -Fxq 'type=1,product=aibox-workspace' .aibox/args
grep -Fq "path=$PWD/.aibox/workspace," .aibox/args
rm -rf .aibox/workspace .aibox/mitmdump.pid
if "$launcher" up; then exit 1; fi # never silently use a disposable home

cd "$tmp"
git init -q legacy-test
cd legacy-test
mkdir -p .aibox/workspace
printf 'original' > .aibox/aibox.qcow2
"$launcher" init
"$launcher" up
grep -Fxq "file=$PWD/.aibox/aibox.qcow2,format=qcow2,if=virtio" .aibox/args
! grep -Eq 'snapshot=on|virtfs|aibox-home' .aibox/args || exit 1
if "$launcher" migrate; then exit 1; fi
[[ $(<.aibox/aibox.qcow2) == original && ! -e .aibox/storage-mode ]]

# Exercise cutover ordering with a simulated snapshot boot/copy/poweroff.
rmdir .aibox/workspace
rm .aibox/mitmdump.pid
printf '#!/bin/sh\nprintf "99999999\\n" > qemu.pid\n' > "$tmp/bin/qemu-system-x86_64"
printf '#!/bin/sh\ncase "$*" in *"sudo bash -se") exit "${COPY_STATUS:-0}";; esac\n' > "$tmp/bin/ssh"
chmod +x "$tmp/bin/ssh"
if COPY_STATUS=1 "$launcher" migrate; then exit 1; fi
[[ ! -e .aibox/workspace && ! -e .aibox/storage-mode ]]
"$launcher" down
"$launcher" migrate
[[ -d .aibox/workspace && $(<.aibox/storage-mode) == workspace ]]
[[ $(<.aibox/aibox.qcow2) == original ]]
